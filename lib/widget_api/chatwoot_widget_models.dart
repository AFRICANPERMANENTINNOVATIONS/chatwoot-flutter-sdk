import 'dart:convert';
import 'dart:typed_data';

/// Who wrote a message, from the widget API's integer `message_type`.
enum ChatwootWidgetMessageType {
  /// Sent by the contact (the person using the app). `0`.
  incoming,

  /// Sent by an agent or a bot. `1`.
  outgoing,

  /// A conversation event, such as "Conversation was resolved". `2`.
  activity,

  /// A template message, such as a form or a survey. `3`.
  template;

  static ChatwootWidgetMessageType fromJson(Object? value) {
    final raw = value is num ? value.toInt() : int.tryParse('$value');
    if (raw == null) {
      return switch ('$value') {
        'incoming' => incoming,
        'activity' => activity,
        'template' => template,
        _ => outgoing,
      };
    }
    return switch (raw) {
      0 => incoming,
      2 => activity,
      3 => template,
      _ => outgoing,
    };
  }
}

/// A file attached to a message.
class ChatwootWidgetAttachment {
  const ChatwootWidgetAttachment({
    required this.fileType,
    required this.dataUrl,
    this.id,
    this.thumbUrl,
    this.extension,
    this.fileSize,
  });

  final int? id;

  /// Chatwoot's kind of file: `image`, `audio`, `video`, `file`, `location`...
  final String fileType;
  final String dataUrl;
  final String? thumbUrl;
  final String? extension;
  final int? fileSize;

  bool get isImage {
    if (fileType.toLowerCase() == 'image') return true;
    final ext = (extension ?? '').toLowerCase().replaceFirst('.', '');
    return const {'jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'heif'}.contains(ext);
  }

  /// The last path segment of [dataUrl], or `Attachment` when it has none.
  String get fileName {
    final segments = Uri.tryParse(dataUrl)?.pathSegments.where((s) => s.isNotEmpty).toList() ?? const [];
    return segments.isEmpty ? 'Attachment' : Uri.decodeComponent(segments.last);
  }

  factory ChatwootWidgetAttachment.fromJson(Map<String, dynamic> json) => ChatwootWidgetAttachment(
        id: _int(json['id']),
        fileType: (json['file_type'] ?? 'file').toString(),
        dataUrl: (json['data_url'] ?? '').toString(),
        thumbUrl: _nonEmpty(json['thumb_url']),
        extension: _nonEmpty(json['extension']),
        fileSize: _int(json['file_size']),
      );
}

/// A message in the conversation, as the widget API and its websocket send it.
class ChatwootWidgetMessage {
  const ChatwootWidgetMessage({
    required this.id,
    required this.content,
    required this.messageType,
    required this.createdAt,
    this.conversationId,
    this.inboxId,
    this.echoId,
    this.senderName,
    this.senderAvatarUrl,
    this.attachments = const [],
    this.isPrivate = false,
  });

  final int id;
  final String content;
  final ChatwootWidgetMessageType messageType;
  final DateTime createdAt;

  /// The conversation's display id, as agents see it.
  final int? conversationId;

  /// The inbox the message belongs to. The websocket also carries the
  /// contact's messages from its other inboxes, so a chat checks this.
  final int? inboxId;

  /// The id the sender chose for a message it sent, echoed back by the
  /// websocket so the sender can match it to the message it is showing.
  final String? echoId;
  final String? senderName;
  final String? senderAvatarUrl;
  final List<ChatwootWidgetAttachment> attachments;

  /// A note between agents. The widget never shows one.
  final bool isPrivate;

  bool get isFromContact => messageType == ChatwootWidgetMessageType.incoming;

  bool get isEmpty => content.trim().isEmpty && attachments.isEmpty;

  factory ChatwootWidgetMessage.fromJson(Map<String, dynamic> json) {
    final sender = json['sender'];
    final attachments = json['attachments'];
    return ChatwootWidgetMessage(
      id: _int(json['id']) ?? 0,
      content: (json['content'] ?? '').toString(),
      messageType: ChatwootWidgetMessageType.fromJson(json['message_type']),
      createdAt: _time(json['created_at']),
      conversationId: _int(json['conversation_id']),
      inboxId: _int(json['inbox_id']),
      echoId: _nonEmpty(json['echo_id']),
      senderName: sender is Map ? _nonEmpty(sender['available_name'] ?? sender['name']) : null,
      senderAvatarUrl: sender is Map ? _nonEmpty(sender['avatar_url'] ?? sender['thumbnail']) : null,
      attachments: [
        if (attachments is List)
          for (final a in attachments.whereType<Map>()) ChatwootWidgetAttachment.fromJson(a.cast<String, dynamic>()),
      ],
      isPrivate: json['private'] == true,
    );
  }
}

/// The contact's current conversation.
class ChatwootWidgetConversation {
  const ChatwootWidgetConversation({required this.id, required this.status});

  /// The display id, as agents see it.
  final int id;

  /// `open`, `pending`, `snoozed` or `resolved`.
  final String status;

  bool get isResolved => status == 'resolved';

  /// Null when [json] has no conversation, which the API sends as `{}`.
  static ChatwootWidgetConversation? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = _int(json['id']);
    if (id == null) return null;
    return ChatwootWidgetConversation(id: id, status: (json['status'] ?? 'open').toString());
  }
}

/// What `POST /api/v1/widget/config` answers: the visitor's session.
class ChatwootWidgetSession {
  const ChatwootWidgetSession({
    required this.authToken,
    required this.pubsubToken,
    this.contactId,
    this.inboxId,
    this.enabledFeatures = const {},
    this.allowMessagesAfterResolved = true,
  });

  /// The JWT the widget API takes as `X-Auth-Token`. It names the contact
  /// inbox, so whoever holds it reads that conversation: keep it secret.
  final String authToken;

  /// Subscribes the websocket to this contact's events.
  final String pubsubToken;
  final int? contactId;

  /// The session's inbox, read from [authToken]'s payload.
  final int? inboxId;

  /// The inbox's widget features, such as `end_conversation` and `attachments`.
  final Set<String> enabledFeatures;

  /// Whether the contact can write again in a resolved conversation (which
  /// reopens it). When false, a message after a resolve is refused.
  final bool allowMessagesAfterResolved;

  bool get canEndConversation => enabledFeatures.contains('end_conversation');

  factory ChatwootWidgetSession.fromJson(Map<String, dynamic> json) {
    final channel = json['website_channel_config'];
    final contact = json['contact'];
    final features = channel is Map ? channel['enabled_features'] : null;
    final authToken = (channel is Map ? channel['auth_token'] : null)?.toString() ?? '';
    return ChatwootWidgetSession(
      authToken: authToken,
      inboxId: inboxIdOf(authToken),
      pubsubToken: (contact is Map ? contact['pubsub_token'] : null)?.toString() ?? '',
      contactId: contact is Map ? _int(contact['id']) : null,
      enabledFeatures: {
        if (features is List)
          for (final f in features) '$f',
      },
      allowMessagesAfterResolved: channel is Map ? channel['allow_messages_after_resolved'] != false : true,
    );
  }
}

/// A file to send. Has a [path], or [bytes] when the picker gave no path
/// (Android content providers can hand over a stream with no file behind it).
class ChatwootUpload {
  const ChatwootUpload({required this.fileName, this.path, this.bytes, this.mimeType})
      : assert(path != null || bytes != null, 'an upload needs a path or bytes');

  final String fileName;
  final String? path;
  final Uint8List? bytes;
  final String? mimeType;
}

/// The `inbox_id` in a widget token's (JWT) payload, or null when unreadable.
int? inboxIdOf(String token) {
  final parts = token.split('.');
  if (parts.length != 3) return null;
  try {
    final payload = jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))));
    return payload is Map ? _int(payload['inbox_id']) : null;
  } catch (_) {
    return null;
  }
}

int? _int(Object? value) => value is num ? value.toInt() : int.tryParse('${value ?? ''}');

String? _nonEmpty(Object? value) {
  final s = value?.toString().trim();
  return (s == null || s.isEmpty || s == 'null') ? null : s;
}

/// Unix seconds (the widget API) or an ISO string; now when neither.
DateTime _time(Object? value) {
  if (value is num) return DateTime.fromMillisecondsSinceEpoch(value.toInt() * 1000, isUtc: true).toLocal();
  if (value is String) {
    final asInt = int.tryParse(value);
    if (asInt != null) return DateTime.fromMillisecondsSinceEpoch(asInt * 1000, isUtc: true).toLocal();
    return DateTime.tryParse(value)?.toLocal() ?? DateTime.now();
  }
  return DateTime.now();
}
