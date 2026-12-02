import 'package:dio/dio.dart';
import 'package:http_parser/http_parser.dart';

import 'chatwoot_widget_models.dart';

/// A widget API call that failed. [statusCode] is null when no response came.
class ChatwootWidgetApiException implements Exception {
  ChatwootWidgetApiException(this.statusCode, this.message);

  final int? statusCode;
  final String message;

  /// The server refused the call for this session (bad or expired token).
  bool get isUnauthorized => statusCode == 401 || statusCode == 404;

  @override
  String toString() => 'ChatwootWidgetApiException($statusCode): $message';
}

/// Chatwoot's website-widget API (`/api/v1/widget/...`), called natively.
///
/// This is the API the website live-chat widget itself calls. Using it rather
/// than the Client API (`/public/api/v1/inboxes/...`) keeps a native chat on
/// the same **website inbox** the webview widget used: the same agents and
/// routing, the same HMAC identity (`set_user`), and the same conversation
/// history, with no migration.
///
/// Every call carries the inbox's [websiteToken] and, once [authToken] is set,
/// the visitor's session as `X-Auth-Token`. Start with [config], which creates
/// or resumes the session.
class ChatwootWidgetApi {
  ChatwootWidgetApi({
    required String baseUrl,
    required this.websiteToken,
    this.locale,
    this.authToken,
    Dio? dio,
  }) : _dio = dio ?? Dio() {
    _dio.options
      ..baseUrl = baseUrl
      ..connectTimeout = const Duration(seconds: 20)
      ..receiveTimeout = const Duration(seconds: 30);
  }

  final String websiteToken;
  final String? locale;

  /// The visitor's session token. Set by [config] and [setUser].
  String? authToken;

  final Dio _dio;

  Map<String, dynamic> get _query => {'website_token': websiteToken, if (locale != null) 'locale': locale};

  Options get _options => Options(headers: {if (authToken != null) 'X-Auth-Token': authToken});

  /// Creates the visitor's session, or resumes the one [authToken] names when
  /// it belongs to this inbox. Sets [authToken] to the session's token.
  Future<ChatwootWidgetSession> config() async {
    final data = await _call(() => _dio.post('/api/v1/widget/config', queryParameters: _query, options: _options));
    final session = ChatwootWidgetSession.fromJson(_map(data));
    if (session.authToken.isEmpty || session.pubsubToken.isEmpty) {
      throw ChatwootWidgetApiException(null, 'config answered without a session');
    }
    authToken = session.authToken;
    return session;
  }

  /// Identifies the visitor as [identifier], verified by [identifierHash]
  /// (HMAC-SHA256 of the identifier with the inbox's secret).
  ///
  /// When the session belonged to someone else, Chatwoot moves it to a new
  /// contact and answers a new token: [authToken] is updated and `true` is
  /// returned, and the caller must call [config] again for the new contact's
  /// pubsub token.
  Future<bool> setUser({
    required String identifier,
    required String identifierHash,
    String? name,
    String? email,
    String? avatarUrl,
    Map<String, Object?>? customAttributes,
  }) async {
    final data = await _call(
      () => _dio.patch(
        '/api/v1/widget/contact/set_user',
        queryParameters: _query,
        options: _options,
        data: {
          'website_token': websiteToken,
          'identifier': identifier,
          'identifier_hash': identifierHash,
          if (name != null && name.isNotEmpty) 'name': name,
          if (email != null && email.isNotEmpty) 'email': email,
          if (avatarUrl != null && avatarUrl.isNotEmpty) 'avatar_url': avatarUrl,
          if (customAttributes != null && customAttributes.isNotEmpty) 'custom_attributes': customAttributes,
        },
      ),
    );
    final newToken = data is Map ? data['widget_auth_token']?.toString() : null;
    if (newToken == null || newToken.isEmpty || newToken == authToken) return false;
    authToken = newToken;
    return true;
  }

  /// The visitor's current conversation, or null when there is none yet.
  Future<ChatwootWidgetConversation?> getConversation() async {
    final data = await _call(() => _dio.get('/api/v1/widget/conversations', queryParameters: _query, options: _options));
    return ChatwootWidgetConversation.fromJson(data);
  }

  /// Messages of the current conversation, oldest first.
  ///
  /// With [before], the page of messages older than that id; with [after], the
  /// ones newer than it (what was missed while offline). Private notes are left out.
  Future<List<ChatwootWidgetMessage>> getMessages({int? before, int? after}) async {
    final data = await _call(
      () => _dio.get(
        '/api/v1/widget/messages',
        queryParameters: {..._query, if (before != null) 'before': before, if (after != null) 'after': after},
        options: _options,
      ),
    );
    final payload = data is Map ? data['payload'] : data;
    final messages = [
      if (payload is List)
        for (final m in payload.whereType<Map>()) ChatwootWidgetMessage.fromJson(m.cast<String, dynamic>()),
    ]..removeWhere((m) => m.isPrivate);
    messages.sort((a, b) => a.id.compareTo(b.id));
    return messages;
  }

  /// Sends a text message. Starts a conversation when there is none, with
  /// [customAttributes] on it.
  Future<ChatwootWidgetMessage> sendMessage({
    required String content,
    required String echoId,
    Map<String, Object?>? customAttributes,
  }) async {
    final data = await _call(
      () => _dio.post(
        '/api/v1/widget/messages',
        queryParameters: _query,
        options: _options,
        data: {
          'website_token': websiteToken,
          'message': {'content': content, 'echo_id': echoId, 'timestamp': DateTime.now().toUtc().toIso8601String()},
          if (customAttributes != null && customAttributes.isNotEmpty) 'custom_attributes': customAttributes,
        },
      ),
    );
    return ChatwootWidgetMessage.fromJson(_map(data));
  }

  /// Sends [upload] as a message, with an optional caption [content].
  Future<ChatwootWidgetMessage> sendAttachment({
    required ChatwootUpload upload,
    required String echoId,
    String content = '',
    Map<String, Object?>? customAttributes,
    void Function(int sent, int total)? onProgress,
  }) async {
    final mime = upload.mimeType == null ? null : MediaType.parse(upload.mimeType!);
    final file = upload.bytes != null
        ? MultipartFile.fromBytes(upload.bytes!, filename: upload.fileName, contentType: mime)
        : await MultipartFile.fromFile(upload.path!, filename: upload.fileName, contentType: mime);
    final form = FormData.fromMap({
      'website_token': websiteToken,
      'message[content]': content,
      'message[echo_id]': echoId,
      'message[timestamp]': DateTime.now().toUtc().toIso8601String(),
      'message[attachments][]': [file],
      if (customAttributes != null)
        for (final entry in customAttributes.entries)
          if (entry.value != null) 'custom_attributes[${entry.key}]': '${entry.value}',
    });
    final data = await _call(
      () => _dio.post(
        '/api/v1/widget/messages',
        queryParameters: _query,
        options: _options,
        data: form,
        onSendProgress: onProgress,
      ),
    );
    return ChatwootWidgetMessage.fromJson(_map(data));
  }

  /// Starts a new conversation with a first text message — what the website
  /// widget does when the inbox refuses messages in a resolved conversation
  /// (`allow_messages_after_resolved` off).
  Future<ChatwootWidgetConversation?> startConversation({
    required String content,
    required String echoId,
    Map<String, Object?>? customAttributes,
  }) async {
    final data = await _call(
      () => _dio.post(
        '/api/v1/widget/conversations',
        queryParameters: _query,
        options: _options,
        data: {
          'website_token': websiteToken,
          'message': {'content': content, 'echo_id': echoId, 'timestamp': DateTime.now().toUtc().toIso8601String()},
          if (customAttributes != null && customAttributes.isNotEmpty) 'custom_attributes': customAttributes,
        },
      ),
    );
    return ChatwootWidgetConversation.fromJson(data);
  }

  /// Replaces the current conversation's custom attributes — the whole hash:
  /// Chatwoot does not merge, so attributes set before are gone.
  Future<void> setConversationAttributes(Map<String, Object?> attributes) => _call(
        () => _dio.post(
          '/api/v1/widget/conversations/set_custom_attributes',
          queryParameters: _query,
          options: _options,
          data: {'website_token': websiteToken, 'custom_attributes': attributes},
        ),
      );

  /// Resolves the current conversation ("End conversation"). Refused (403)
  /// when the inbox does not let visitors end conversations.
  Future<void> resolveConversation() => _call(
        () => _dio.get('/api/v1/widget/conversations/toggle_status', queryParameters: _query, options: _options),
      );

  /// Marks the conversation read up to now, for the agent's "seen" ticks.
  Future<void> markSeen() => _call(
        () => _dio.post(
          '/api/v1/widget/conversations/update_last_seen',
          queryParameters: _query,
          options: _options,
          data: {'website_token': websiteToken},
        ),
      );

  void close() => _dio.close();

  Future<Object?> _call(Future<Response<dynamic>> Function() request) async {
    try {
      return (await request()).data;
    } on DioException catch (e) {
      throw ChatwootWidgetApiException(e.response?.statusCode, e.message ?? e.type.name);
    }
  }

  static Map<String, dynamic> _map(Object? data) {
    if (data is Map<String, dynamic>) return data;
    if (data is Map) return data.cast<String, dynamic>();
    throw ChatwootWidgetApiException(null, 'expected a JSON object, got ${data.runtimeType}');
  }
}
