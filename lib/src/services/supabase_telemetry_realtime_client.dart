// Authenticated Supabase Realtime transport for sanitized client telemetry.
//
// Realtime Broadcast is not durable storage: callers also persist every row
// through the idempotent REST outbox. A pure lifecycle reducer is the sole
// owner of socket intent; this class only interprets network and timer effects.
import 'dart:async';
import 'dart:convert';

import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/app_config.dart';
import 'supabase_realtime_lifecycle.dart';

typedef TelemetryWebSocketFactory = WebSocketChannel Function(Uri uri);

List<Map<String, Object?>> boundedTelemetryQueue({
  required List<Map<String, Object?>> current,
  required Map<String, Object?> next,
  required int limit,
}) {
  final appended = <Map<String, Object?>>[
    ...current,
    Map<String, Object?>.unmodifiable(next),
  ];
  final start = appended.length > limit ? appended.length - limit : 0;
  return List<Map<String, Object?>>.unmodifiable(appended.skip(start));
}

class SupabaseTelemetryRealtimeClient {
  SupabaseTelemetryRealtimeClient({TelemetryWebSocketFactory? channelFactory})
    : _channelFactory = channelFactory ?? WebSocketChannel.connect;

  static const _maxQueuedEvents = 200;
  static const _heartbeatInterval = Duration(seconds: 25);
  static const _authenticationTimeout = Duration(seconds: 10);
  static const _maxFrameCharacters = 64 * 1024;

  final TelemetryWebSocketFactory _channelFactory;
  List<Map<String, Object?>> _pending = const [];

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  Timer? _heartbeatTimer;
  Timer? _authenticationTimer;
  Timer? _reconnectTimer;
  AppConfig? _config;
  String _accessToken = '';
  String _userId = '';
  String _topic = '';
  String? _joinReference;
  int _nextReference = 1;
  SupabaseRealtimeLifecycle _lifecycle = const SupabaseRealtimeLifecycle();

  bool get isConnected => _lifecycle.isConnected;
  SupabaseRealtimeLifecycle get lifecycle => _lifecycle;

  /// Starts or refreshes the authenticated channel for one account.
  void connect({
    required AppConfig config,
    required String accessToken,
    required String userId,
  }) {
    final token = accessToken.trim();
    final subject = userId.trim();
    if (token.isEmpty || subject.isEmpty) {
      close();
      return;
    }
    final changed =
        _config?.supabaseUrl != config.supabaseUrl ||
        _config?.supabaseAnonKey != config.supabaseAnonKey ||
        _accessToken != token ||
        _userId != subject;
    _config = config;
    _accessToken = token;
    _userId = subject;
    _topic = 'client_telemetry:$subject';
    if (changed ||
        _lifecycle.phase == SupabaseRealtimePhase.idle ||
        _lifecycle.phase == SupabaseRealtimePhase.closed) {
      _dispatch(SupabaseRealtimeInput.configure);
    }
  }

  /// Queues while disconnected. Publishing never opens a socket or cancels a
  /// reducer-owned backoff timer; only lifecycle effects may do that.
  void publish(Map<String, Object?> sanitizedTelemetryRow) {
    final payload = Map<String, Object?>.unmodifiable(sanitizedTelemetryRow);
    if (!isConnected) {
      _pending = boundedTelemetryQueue(
        current: _pending,
        next: payload,
        limit: _maxQueuedEvents,
      );
      return;
    }
    _sendBroadcast(payload);
  }

  void close() {
    _pending = const [];
    _dispatch(SupabaseRealtimeInput.close);
  }

  static Uri realtimeUri(AppConfig config) {
    final base = Uri.parse(config.supabaseUrl.trim());
    final baseSegments = base.pathSegments.where((part) => part.isNotEmpty);
    return base.replace(
      scheme: base.scheme == 'https' ? 'wss' : 'ws',
      pathSegments: [...baseSegments, 'realtime', 'v1', 'websocket'],
      queryParameters: {
        'apikey': config.supabaseAnonKey.trim(),
        'vsn': '1.0.0',
      },
      fragment: null,
    );
  }

  void _dispatch(SupabaseRealtimeInput input, {int? eventGeneration}) {
    final transition = _lifecycle.advance(
      input,
      eventGeneration: eventGeneration,
    );
    _lifecycle = transition.state;
    for (final effect in transition.effects) {
      _perform(effect);
    }
  }

  void _perform(SupabaseRealtimeEffect effect) {
    switch (effect) {
      case SupabaseRealtimeEffect.closeTransport:
        _closeTransport();
      case SupabaseRealtimeEffect.openTransport:
        _openTransport();
      case SupabaseRealtimeEffect.sendJoin:
        _sendJoin();
      case SupabaseRealtimeEffect.startAuthenticationTimeout:
        _startAuthenticationTimeout();
      case SupabaseRealtimeEffect.cancelAuthenticationTimeout:
        _authenticationTimer?.cancel();
        _authenticationTimer = null;
      case SupabaseRealtimeEffect.startHeartbeat:
        _startHeartbeat();
      case SupabaseRealtimeEffect.sendHeartbeat:
        _send(event: 'heartbeat', payload: const {});
      case SupabaseRealtimeEffect.scheduleReconnect:
        _scheduleReconnect();
    }
  }

  void _openTransport() {
    final config = _config;
    if (_lifecycle.phase != SupabaseRealtimePhase.connecting ||
        config == null ||
        _accessToken.isEmpty ||
        _userId.isEmpty ||
        _channel != null) {
      return;
    }
    final generation = _lifecycle.generation;
    try {
      final channel = _channelFactory(realtimeUri(config));
      _channel = channel;
      _subscription = channel.stream.listen(
        (raw) => _handleMessage(generation, channel, raw),
        onError: (_, _) => _handleTransportFailure(generation, channel),
        onDone: () => _handleTransportFailure(generation, channel),
        cancelOnError: true,
      );
      unawaited(
        channel.ready.then<void>(
          (_) {},
          onError: (_, _) => _handleTransportFailure(generation, channel),
        ),
      );
      _dispatch(
        SupabaseRealtimeInput.transportBound,
        eventGeneration: generation,
      );
    } catch (_) {
      _dispatch(
        SupabaseRealtimeInput.transportFailed,
        eventGeneration: generation,
      );
    }
  }

  void _sendJoin() {
    final reference = '${_nextReference++}';
    _joinReference = reference;
    _send(
      event: 'phx_join',
      reference: reference,
      payload: {
        'config': {
          'broadcast': {'ack': false, 'self': false},
          'private': true,
        },
        'access_token': _accessToken,
      },
    );
  }

  void _handleMessage(int generation, WebSocketChannel channel, dynamic raw) {
    if (!_owns(generation, channel) ||
        raw is! String ||
        raw.length > _maxFrameCharacters) {
      return;
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map || decoded['event']?.toString() != 'phx_reply') {
        return;
      }
      if (decoded['topic']?.toString() != _topic ||
          decoded['ref']?.toString() != _joinReference) {
        return;
      }
      final payload = decoded['payload'];
      if (payload is! Map) return;
      if (payload['status'] == 'ok') {
        final wasAuthenticating =
            _lifecycle.phase == SupabaseRealtimePhase.authenticating;
        _dispatch(
          SupabaseRealtimeInput.authenticated,
          eventGeneration: generation,
        );
        if (wasAuthenticating && isConnected) _drainPending();
      } else if (payload['status'] == 'error') {
        _handleTransportFailure(generation, channel);
      }
    } catch (_) {
      // Optional realtime telemetry must never affect recording.
    }
  }

  void _sendBroadcast(Map<String, Object?> row) {
    _send(
      event: 'broadcast',
      payload: {
        'event': 'telemetry',
        'payload': {'schema': 'sonus_client_log_entries.v1', 'entry': row},
      },
    );
  }

  void _send({
    required String event,
    required Map<String, Object?> payload,
    String? reference,
  }) {
    final channel = _channel;
    final generation = _lifecycle.generation;
    if (channel == null || _topic.isEmpty) return;
    try {
      channel.sink.add(
        jsonEncode({
          'topic': _topic,
          'event': event,
          'payload': payload,
          'ref': reference ?? '${_nextReference++}',
        }),
      );
    } catch (_) {
      _handleTransportFailure(generation, channel);
    }
  }

  void _drainPending() {
    if (!isConnected) return;
    final pending = _pending;
    _pending = const [];
    for (final row in pending) {
      _sendBroadcast(row);
      if (!isConnected) break;
    }
  }

  void _startAuthenticationTimeout() {
    _authenticationTimer?.cancel();
    final generation = _lifecycle.generation;
    _authenticationTimer = Timer(_authenticationTimeout, () {
      _dispatch(
        SupabaseRealtimeInput.authenticationTimedOut,
        eventGeneration: generation,
      );
    });
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    final generation = _lifecycle.generation;
    _heartbeatTimer = Timer.periodic(_heartbeatInterval, (_) {
      _dispatch(
        SupabaseRealtimeInput.heartbeatTimer,
        eventGeneration: generation,
      );
    });
  }

  void _scheduleReconnect() {
    if (_lifecycle.phase != SupabaseRealtimePhase.waitingToRetry ||
        _config == null) {
      return;
    }
    final generation = _lifecycle.generation;
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(_lifecycle.reconnectDelay, () {
      _dispatch(SupabaseRealtimeInput.retryTimer, eventGeneration: generation);
    });
  }

  bool _owns(int generation, WebSocketChannel channel) =>
      generation == _lifecycle.generation && identical(_channel, channel);

  void _handleTransportFailure(int generation, WebSocketChannel channel) {
    if (!_owns(generation, channel)) return;
    _dispatch(
      SupabaseRealtimeInput.transportFailed,
      eventGeneration: generation,
    );
  }

  void _closeTransport() {
    _joinReference = null;
    _authenticationTimer?.cancel();
    _authenticationTimer = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    final subscription = _subscription;
    _subscription = null;
    final channel = _channel;
    _channel = null;
    if (subscription != null) unawaited(subscription.cancel());
    if (channel != null) unawaited(channel.sink.close());
  }
}
