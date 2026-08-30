// Supabase-first live device presence over the documented Realtime protocol.
//
// Presence is ephemeral. Durable device registration/revocation remains in the
// devices table. A pure reducer owns every socket transition; this class only
// interprets reducer effects at WebSocket, timer, and clock boundaries.
import 'dart:async';
import 'dart:convert';

import 'package:rxdart/rxdart.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/app_config.dart';
import 'device_registry.dart';
import 'supabase_realtime_lifecycle.dart';
import 'supabase_telemetry_realtime_client.dart'
    show SupabaseTelemetryRealtimeClient;

typedef DevicePresenceWebSocketFactory = WebSocketChannel Function(Uri uri);

class DevicePresenceSnapshot {
  const DevicePresenceSnapshot({
    this.connected = false,
    this.onlineDeviceIds = const <String>{},
    this.syncedAtUtc,
  });

  final bool connected;
  final Set<String> onlineDeviceIds;
  final DateTime? syncedAtUtc;

  bool isOnline(String deviceId) => onlineDeviceIds.contains(deviceId);
}

bool sameDevicePresenceSnapshot(
  DevicePresenceSnapshot left,
  DevicePresenceSnapshot right,
) =>
    left.connected == right.connected &&
    left.onlineDeviceIds.length == right.onlineDeviceIds.length &&
    left.onlineDeviceIds.containsAll(right.onlineDeviceIds);

Map<String, Set<String>> _immutablePresenceRefs(
  Map<String, Set<String>> refs,
) => Map<String, Set<String>>.unmodifiable({
  for (final entry in refs.entries)
    entry.key: Set<String>.unmodifiable(entry.value),
});

/// Pure, bounded decoder for a Realtime `presence_state` payload.
Map<String, Set<String>> presenceRefsFromState(Object? payload) {
  if (payload is! Map) return const <String, Set<String>>{};
  final result = <String, Set<String>>{};
  for (final entry in payload.entries.take(256)) {
    final deviceId = entry.key.toString().trim();
    if (deviceId.isEmpty || deviceId.length > 128 || entry.value is! Map) {
      continue;
    }
    final metas = (entry.value as Map)['metas'];
    if (metas is! List) continue;
    final refs = <String>{};
    for (final meta in metas.take(16)) {
      if (meta is! Map) continue;
      final ref = meta['phx_ref']?.toString().trim() ?? '';
      if (ref.isNotEmpty && ref.length <= 128) refs.add(ref);
    }
    if (refs.isNotEmpty) result[deviceId] = refs;
  }
  return _immutablePresenceRefs(result);
}

/// Purely applies one `presence_diff`, retaining a device until its final
/// connection leaves.
Map<String, Set<String>> presenceRefsAfterDiff(
  Map<String, Set<String>> state,
  Object? payload,
) {
  if (payload is! Map) return _immutablePresenceRefs(state);
  final next = <String, Set<String>>{
    for (final entry in state.entries) entry.key: Set<String>.of(entry.value),
  };
  final joins = presenceRefsFromState(payload['joins']);
  for (final entry in joins.entries) {
    next.putIfAbsent(entry.key, () => <String>{}).addAll(entry.value);
  }
  final leaves = presenceRefsFromState(payload['leaves']);
  for (final entry in leaves.entries) {
    final current = next[entry.key];
    if (current == null) continue;
    current.removeAll(entry.value);
    if (current.isEmpty) next.remove(entry.key);
  }
  return _immutablePresenceRefs(next);
}

/// Compatibility wrapper for existing callers. New code should use the pure
/// [presenceRefsAfterDiff] value-returning transform.
void applyPresenceDiff(Map<String, Set<String>> state, Object? payload) {
  final next = presenceRefsAfterDiff(state, payload);
  state
    ..clear()
    ..addAll({
      for (final entry in next.entries) entry.key: Set<String>.of(entry.value),
    });
}

class SupabaseDevicePresenceClient {
  SupabaseDevicePresenceClient({DevicePresenceWebSocketFactory? channelFactory})
    : _channelFactory = channelFactory ?? WebSocketChannel.connect;

  static const _heartbeatInterval = Duration(seconds: 25);
  static const _authenticationTimeout = Duration(seconds: 10);
  static const _maxFrameCharacters = 64 * 1024;

  final DevicePresenceWebSocketFactory _channelFactory;
  final BehaviorSubject<DevicePresenceSnapshot> _snapshots =
      BehaviorSubject<DevicePresenceSnapshot>.seeded(
        const DevicePresenceSnapshot(),
      );
  Map<String, Set<String>> _presenceRefs = const {};

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  Timer? _heartbeatTimer;
  Timer? _authenticationTimer;
  Timer? _reconnectTimer;
  AppConfig? _config;
  String _accessToken = '';
  String _userId = '';
  String _deviceId = '';
  String _platform = '';
  String _topic = '';
  String? _joinReference;
  int _nextReference = 1;
  SupabaseRealtimeLifecycle _lifecycle = const SupabaseRealtimeLifecycle();

  Stream<DevicePresenceSnapshot> get snapshots =>
      _snapshots.distinct(sameDevicePresenceSnapshot);
  bool get isConnected => _lifecycle.isConnected;
  SupabaseRealtimeLifecycle get lifecycle => _lifecycle;

  void connect({
    required AppConfig config,
    required String accessToken,
    required String userId,
    required String deviceId,
    required String platform,
  }) {
    final token = accessToken.trim();
    final subject = userId.trim();
    final install = deviceId.trim();
    if (token.isEmpty || subject.isEmpty || install.isEmpty) {
      close();
      return;
    }
    final changed =
        _config?.supabaseUrl != config.supabaseUrl ||
        _config?.supabaseAnonKey != config.supabaseAnonKey ||
        _accessToken != token ||
        _userId != subject ||
        _deviceId != install;
    _config = config;
    _accessToken = token;
    _userId = subject;
    _deviceId = install;
    _platform = platform.trim().toLowerCase();
    _topic = 'realtime:device_presence:$subject';
    if (changed ||
        _lifecycle.phase == SupabaseRealtimePhase.idle ||
        _lifecycle.phase == SupabaseRealtimePhase.closed) {
      _dispatch(SupabaseRealtimeInput.configure);
    }
  }

  void close() {
    _dispatch(SupabaseRealtimeInput.close);
  }

  Future<void> dispose() async {
    close();
    await _snapshots.close();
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
        _send(event: 'heartbeat', payload: const {}, topic: 'phoenix');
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
        _deviceId.isEmpty ||
        _channel != null) {
      return;
    }
    final generation = _lifecycle.generation;
    try {
      final channel = _channelFactory(
        SupabaseTelemetryRealtimeClient.realtimeUri(config),
      );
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
      joinReference: reference,
      payload: {
        'config': {
          'broadcast': {'ack': false, 'self': false},
          'presence': {'enabled': true, 'key': _deviceId},
          'postgres_changes': const [],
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
      if (decoded is! Map || decoded['topic']?.toString() != _topic) return;
      final event = decoded['event']?.toString();
      final payload = decoded['payload'];
      if (event == 'phx_reply' &&
          decoded['ref']?.toString() == _joinReference &&
          payload is Map) {
        if (payload['status'] == 'ok') {
          final wasAuthenticating =
              _lifecycle.phase == SupabaseRealtimePhase.authenticating;
          _dispatch(
            SupabaseRealtimeInput.authenticated,
            eventGeneration: generation,
          );
          if (wasAuthenticating && isConnected) {
            _track();
            _emit();
          }
        } else if (payload['status'] == 'error') {
          _handleTransportFailure(generation, channel);
        }
        return;
      }
      if (!isConnected) return;
      if (event == 'presence_state') {
        _presenceRefs = presenceRefsFromState(payload);
        _emit();
      } else if (event == 'presence_diff') {
        _presenceRefs = presenceRefsAfterDiff(_presenceRefs, payload);
        _emit();
      } else if (event == 'phx_error' || event == 'phx_close') {
        _handleTransportFailure(generation, channel);
      }
    } catch (_) {
      // Presence must never interfere with recording.
    }
  }

  void _track() {
    _send(
      event: 'presence',
      joinReference: _joinReference,
      payload: {
        'type': 'presence',
        'event': 'track',
        'payload': {
          'device_id': _deviceId,
          'platform': _platform,
          if (kSonusAppVersion.trim().isNotEmpty)
            'app_version': kSonusAppVersion.trim(),
          'online_at': DateTime.now().toUtc().toIso8601String(),
        },
      },
    );
  }

  void _send({
    required String event,
    required Map<String, Object?> payload,
    String? reference,
    String? joinReference,
    String? topic,
  }) {
    final channel = _channel;
    final generation = _lifecycle.generation;
    if (channel == null) return;
    try {
      channel.sink.add(
        jsonEncode({
          'topic': topic ?? _topic,
          'event': event,
          'payload': payload,
          'ref': reference ?? '${_nextReference++}',
          'join_ref': ?joinReference,
        }),
      );
    } catch (_) {
      _handleTransportFailure(generation, channel);
    }
  }

  void _emit() {
    if (_snapshots.isClosed) return;
    _snapshots.add(
      DevicePresenceSnapshot(
        connected: isConnected,
        onlineDeviceIds: Set<String>.unmodifiable(_presenceRefs.keys),
        syncedAtUtc: DateTime.now().toUtc(),
      ),
    );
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
    _presenceRefs = const {};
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
    _emit();
  }
}
