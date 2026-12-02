import 'dart:async';
import 'dart:convert';

import 'package:web_socket_channel/web_socket_channel.dart';

import 'chatwoot_widget_models.dart';

/// Something the websocket told the visitor.
sealed class ChatwootWidgetEvent {
  const ChatwootWidgetEvent();
}

/// The socket is subscribed. After a reconnect, fetch what was missed.
class ChatwootSocketConnected extends ChatwootWidgetEvent {
  const ChatwootSocketConnected({required this.isReconnect});
  final bool isReconnect;
}

/// The socket dropped. It reconnects by itself.
class ChatwootSocketDisconnected extends ChatwootWidgetEvent {
  const ChatwootSocketDisconnected();
}

/// `message.created` / `message.updated`.
class ChatwootMessageEvent extends ChatwootWidgetEvent {
  const ChatwootMessageEvent(this.message, {required this.isUpdate});
  final ChatwootWidgetMessage message;
  final bool isUpdate;
}

/// `conversation.status_changed`, or `conversation.created` with its status.
class ChatwootConversationStatusEvent extends ChatwootWidgetEvent {
  const ChatwootConversationStatusEvent({required this.conversationId, required this.status, this.inboxId});
  final int? conversationId;
  final String status;

  /// The conversation's inbox: the contact's other inboxes' events arrive too.
  final int? inboxId;
}

/// `conversation.typing_on` / `conversation.typing_off` from an agent.
class ChatwootTypingEvent extends ChatwootWidgetEvent {
  const ChatwootTypingEvent({required this.isTyping});
  final bool isTyping;
}

/// `contact.merged`: the contact changed, and so did its pubsub token.
class ChatwootContactMergedEvent extends ChatwootWidgetEvent {
  const ChatwootContactMergedEvent(this.pubsubToken);
  final String pubsubToken;
}

/// The widget's live connection: Chatwoot's ActionCable `RoomChannel`,
/// subscribed with the visitor's pubsub token.
///
/// Reconnects with backoff after a drop, and reports each (re)connection so
/// the caller can fetch messages it missed. Sends presence every minute, as
/// the website widget does, so agents see the visitor online.
class ChatwootWidgetSocket {
  ChatwootWidgetSocket({
    required String baseUrl,
    required String pubsubToken,
    WebSocketChannel Function(Uri uri)? connect,
    this.presenceInterval = const Duration(seconds: 60),
    this.maxBackoff = const Duration(seconds: 30),
    this.staleAfter = const Duration(seconds: 20),
  })  : _pubsubToken = pubsubToken,
        _uri = cableUri(baseUrl),
        _connect = connect ?? WebSocketChannel.connect;

  /// `wss://host/cable` for `https://host`, `ws://` for `http://`.
  static Uri cableUri(String baseUrl) {
    final base = Uri.parse(baseUrl);
    return Uri(
      scheme: base.scheme == 'http' ? 'ws' : 'wss',
      host: base.host,
      port: base.hasPort ? base.port : null,
      path: '/cable',
    );
  }

  final Uri _uri;
  final WebSocketChannel Function(Uri uri) _connect;
  final Duration presenceInterval;
  final Duration maxBackoff;

  /// ActionCable pings every 3 seconds. Silence this long means a dead
  /// connection the OS has not noticed (a network change): drop and reconnect.
  final Duration staleAfter;
  String _pubsubToken;

  final _events = StreamController<ChatwootWidgetEvent>.broadcast();
  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  Timer? _presence;
  Timer? _retry;
  Timer? _stale;
  int _attempt = 0;
  bool _everConnected = false;
  bool _closed = false;

  Stream<ChatwootWidgetEvent> get events => _events.stream;

  String get _identifier => jsonEncode({'channel': 'RoomChannel', 'pubsub_token': _pubsubToken});

  /// Opens the connection. Safe to call once; later drops reconnect by themselves.
  void connect() {
    if (_closed) return;
    _retry?.cancel();
    try {
      final channel = _connect(_uri);
      _channel = channel;
      _subscription = channel.stream.listen(_onFrame, onError: (_) => _onDrop(), onDone: _onDrop);
      _watchStale();
    } catch (_) {
      _onDrop();
    }
  }

  /// Subscribes again with [pubsubToken] (after `contact.merged` or a new session).
  void resubscribe(String pubsubToken) {
    if (pubsubToken == _pubsubToken) return;
    _pubsubToken = pubsubToken;
    _teardown();
    _attempt = 0;
    connect();
  }

  /// Reconnects now rather than at the next backoff step, e.g. when the app
  /// comes back to the foreground.
  void reconnectNow() {
    if (_closed || _channel != null) return;
    _attempt = 0;
    connect();
  }

  Future<void> close() async {
    _closed = true;
    _teardown();
    await _events.close();
  }

  void _send(Map<String, Object?> frame) {
    try {
      _channel?.sink.add(jsonEncode(frame));
    } catch (_) {
      // A closed sink: the drop handler reconnects.
    }
  }

  void _watchStale() {
    _stale?.cancel();
    _stale = Timer(staleAfter, _onDrop);
  }

  void _onFrame(dynamic raw) {
    _watchStale();
    Map<String, dynamic> frame;
    try {
      final decoded = jsonDecode(raw is String ? raw : utf8.decode(raw as List<int>));
      if (decoded is! Map) return;
      frame = decoded.cast<String, dynamic>();
    } catch (_) {
      return;
    }

    switch (frame['type']) {
      case 'welcome':
        _send({'command': 'subscribe', 'identifier': _identifier});
        return;
      case 'ping':
        return;
      case 'confirm_subscription':
        final isReconnect = _everConnected;
        _everConnected = true;
        _attempt = 0;
        _startPresence();
        _emit(ChatwootSocketConnected(isReconnect: isReconnect));
        return;
      case 'reject_subscription':
      case 'disconnect':
        _onDrop();
        return;
    }

    final message = frame['message'];
    if (message is! Map) return;
    final event = message['event']?.toString();
    final data = message['data'];
    if (data is! Map) return;
    final json = data.cast<String, dynamic>();

    switch (event) {
      case 'message.created':
      case 'message.updated':
        final parsed = ChatwootWidgetMessage.fromJson(json);
        if (parsed.isPrivate) return;
        _emit(ChatwootMessageEvent(parsed, isUpdate: event == 'message.updated'));
      case 'conversation.status_changed':
      case 'conversation.created':
        final status = json['status']?.toString();
        if (status == null) return;
        final id = json['id'];
        final inbox = json['inbox_id'];
        _emit(
          ChatwootConversationStatusEvent(
            conversationId: id is num ? id.toInt() : null,
            status: status,
            inboxId: inbox is num ? inbox.toInt() : null,
          ),
        );
      case 'conversation.typing_on':
      case 'conversation.typing_off':
        if (json['is_private'] == true) return;
        final user = json['user'];
        // The visitor's own typing comes back too; only an agent's counts.
        if (user is Map && user['type'] == 'contact') return;
        _emit(ChatwootTypingEvent(isTyping: event == 'conversation.typing_on'));
      case 'contact.merged':
        final token = json['pubsub_token']?.toString();
        if (token != null && token.isNotEmpty) {
          _emit(ChatwootContactMergedEvent(token));
          resubscribe(token);
        }
    }
  }

  void _startPresence() {
    _presence?.cancel();
    void send() => _send({
          'command': 'message',
          'identifier': _identifier,
          'data': jsonEncode({'action': 'update_presence', 'pubsub_token': _pubsubToken}),
        });
    send();
    _presence = Timer.periodic(presenceInterval, (_) => send());
  }

  void _onDrop() {
    final wasConnected = _channel != null;
    _teardown();
    if (_closed) return;
    if (wasConnected) _emit(const ChatwootSocketDisconnected());
    final seconds = 1 << _attempt.clamp(0, 5);
    _attempt++;
    final delay = Duration(seconds: seconds) > maxBackoff ? maxBackoff : Duration(seconds: seconds);
    _retry = Timer(delay, connect);
  }

  void _teardown() {
    _stale?.cancel();
    _stale = null;
    _presence?.cancel();
    _presence = null;
    _retry?.cancel();
    _retry = null;
    _subscription?.cancel();
    _subscription = null;
    try {
      _channel?.sink.close();
    } catch (_) {}
    _channel = null;
  }

  void _emit(ChatwootWidgetEvent event) {
    if (!_events.isClosed) _events.add(event);
  }
}
