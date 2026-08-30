// Secondary live presence channel backed by the Rust API server.
//
// Supabase Presence is primary. This channel provides an independent fallback
// and refreshes the Rust server's durable device last_seen_at lease. The pure
// RustPresenceLifecycle reducer is the sole owner of connection intent; this
// class only interprets its effects at the network/timer boundary.
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:rxdart/rxdart.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/app_config.dart';
import '../models/cloud_secrets.dart';
import 'backend_version_contract.dart';
import 'rust_presence_lifecycle.dart';

typedef RustPresenceWebSocketFactory = WebSocketChannel Function(Uri uri);

final class RustPresenceSnapshot {
  const RustPresenceSnapshot({
    this.connected = false,
    this.onlineDeviceIds = const <String>{},
  });

  final bool connected;
  final Set<String> onlineDeviceIds;
}

bool sameRustPresence(RustPresenceSnapshot left, RustPresenceSnapshot right) =>
    left.connected == right.connected &&
    left.onlineDeviceIds.length == right.onlineDeviceIds.length &&
    left.onlineDeviceIds.containsAll(right.onlineDeviceIds);

RustPresenceSnapshot rustPresenceSnapshot({
  required bool connected,
  Set<String> onlineDeviceIds = const <String>{},
}) => RustPresenceSnapshot(
  connected: connected,
  onlineDeviceIds: Set<String>.unmodifiable(onlineDeviceIds),
);

Set<String> rustOnlineDeviceIds(Object? payload) {
  if (payload is! Map || payload['onlineDeviceIds'] is! List) {
    return const <String>{};
  }
  return Set<String>.unmodifiable({
    for (final value in (payload['onlineDeviceIds'] as List).take(256))
      if (value is String &&
          value.trim().isNotEmpty &&
          value.trim().length <= 128)
        value.trim(),
  });
}

final class RustDevicePresenceClient {
  RustDevicePresenceClient({
    RustPresenceWebSocketFactory? channelFactory,
    http.Client? httpClient,
  }) : _channelFactory = channelFactory ?? WebSocketChannel.connect,
       _httpClient = httpClient ?? http.Client() {
    _endpointResolver = BackendEndpointResolver(_httpClient);
  }

  static const _heartbeatInterval = Duration(seconds: 25);
  static const _maxFrameCharacters = 64 * 1024;

  final RustPresenceWebSocketFactory _channelFactory;
  final http.Client _httpClient;
  late final BackendEndpointResolver _endpointResolver;
  final BehaviorSubject<RustPresenceSnapshot> _snapshots =
      BehaviorSubject<RustPresenceSnapshot>.seeded(
        const RustPresenceSnapshot(),
      );

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  Timer? _heartbeatTimer;
  Timer? _reconnectTimer;
  AppConfig? _config;
  String _deviceToken = '';
  Future<void>? _opening;
  RustPresenceLifecycle _lifecycle = const RustPresenceLifecycle();

  Stream<RustPresenceSnapshot> get snapshots =>
      _snapshots.distinct(sameRustPresence);
  RustPresenceLifecycle get lifecycle => _lifecycle;

  static Uri presenceUri(AppConfig config) =>
      _presenceUriForBase(BackendEndpointPolicy.configuredBase(config));

  static Uri _presenceUriForBase(Uri base) {
    final loopback =
        base.host == 'localhost' ||
        base.host == '127.0.0.1' ||
        base.host == '::1' ||
        base.host == '10.0.2.2';
    if (base.host.isEmpty ||
        base.userInfo.isNotEmpty ||
        base.hasQuery ||
        base.hasFragment ||
        (base.scheme != 'https' && !(loopback && base.scheme == 'http'))) {
      throw const FormatException(
        'Backend presence requires HTTPS except loopback development.',
      );
    }
    return base.replace(
      scheme: base.scheme == 'https' ? 'wss' : 'ws',
      pathSegments: [
        ...base.pathSegments.where((part) => part.isNotEmpty),
        'api',
        'mobile',
        'v1',
        'devices',
        'presence',
      ],
      query: '',
      fragment: null,
    );
  }

  void connect({required AppConfig config, required CloudSecrets secrets}) {
    final token = secrets.backendDeviceToken.trim();
    if (config.backendBaseUrl.trim().isEmpty || token.isEmpty) {
      close();
      return;
    }
    final changed =
        _config?.backendBaseUrl != config.backendBaseUrl ||
        _deviceToken != token;
    _config = config;
    _deviceToken = token;
    if (changed ||
        _lifecycle.phase == RustPresencePhase.idle ||
        _lifecycle.phase == RustPresencePhase.closed) {
      _dispatch(RustPresenceInput.configure);
      _emit(const <String>{});
    }
  }

  void close() {
    _dispatch(RustPresenceInput.close);
    _emit(const <String>{});
  }

  Future<void> dispose() async {
    close();
    await _snapshots.close();
    _httpClient.close();
  }

  void _dispatch(RustPresenceInput input, {int? eventGeneration}) {
    final transition = _lifecycle.advance(
      input,
      eventGeneration: eventGeneration,
    );
    _lifecycle = transition.state;
    for (final effect in transition.effects) {
      _perform(effect);
    }
  }

  void _perform(RustPresenceEffect effect) {
    switch (effect) {
      case RustPresenceEffect.closeTransport:
        _closeTransport();
      case RustPresenceEffect.openTransport:
        unawaited(_ensureOpenTransport());
      case RustPresenceEffect.sendAuthentication:
        _sendAuthentication();
      case RustPresenceEffect.startHeartbeat:
        _startHeartbeat();
      case RustPresenceEffect.sendHeartbeat:
        _sendHeartbeat();
      case RustPresenceEffect.scheduleReconnect:
        _scheduleReconnect();
    }
  }

  Future<void> _ensureOpenTransport() {
    final pending = _opening;
    if (pending != null) return pending;
    final started = _resolveAndOpenTransport();
    _opening = started;
    return started.whenComplete(() {
      if (identical(_opening, started)) _opening = null;
    });
  }

  Future<void> _resolveAndOpenTransport() async {
    final config = _config;
    if (_lifecycle.phase != RustPresencePhase.connecting ||
        config == null ||
        _deviceToken.isEmpty) {
      return;
    }
    final generation = _lifecycle.generation;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    try {
      final base = await _endpointResolver.resolve(config);
      if (_lifecycle.phase != RustPresencePhase.connecting ||
          generation != _lifecycle.generation ||
          config != _config ||
          _deviceToken.isEmpty ||
          _channel != null) {
        return;
      }
      final channel = _channelFactory(_presenceUriForBase(base));
      _channel = channel;
      _subscription = channel.stream.listen(
        (raw) => _handleMessage(generation, channel, raw),
        onError: (_, _) => _handleTransportFailure(generation, channel),
        onDone: () => _handleTransportFailure(generation, channel),
        cancelOnError: true,
      );
      unawaited(
        channel.ready.then<void>((_) {
          if (!_owns(generation, channel)) return;
          _dispatch(
            RustPresenceInput.transportReady,
            eventGeneration: generation,
          );
        }, onError: (_, _) => _handleTransportFailure(generation, channel)),
      );
    } catch (_) {
      _dispatch(RustPresenceInput.transportFailed, eventGeneration: generation);
      _emit(const <String>{});
    }
  }

  void _sendAuthentication() {
    final channel = _channel;
    final generation = _lifecycle.generation;
    if (channel == null ||
        _lifecycle.phase != RustPresencePhase.authenticating) {
      return;
    }
    try {
      channel.sink.add(
        jsonEncode({
          'type': 'authenticate',
          'deviceToken': _deviceToken,
          'client': {
            'semver': SonusClientBuild.semver,
            'calver': SonusClientBuild.calver,
            'gitSha': SonusClientBuild.gitSha,
            'protocolMin': SonusClientBuild.protocolMin,
            'protocolMax': SonusClientBuild.protocolMax,
          },
        }),
      );
    } catch (_) {
      _handleTransportFailure(generation, channel);
    }
  }

  void _handleMessage(int generation, WebSocketChannel channel, dynamic raw) {
    if (!_owns(generation, channel) ||
        raw is! String ||
        raw.length > _maxFrameCharacters) {
      return;
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final type = decoded['type']?.toString();
      if (type == 'ready') {
        final wasAuthenticating =
            _lifecycle.phase == RustPresencePhase.authenticating;
        _dispatch(RustPresenceInput.authenticated, eventGeneration: generation);
        if (wasAuthenticating && _lifecycle.acceptsPresence) {
          _emit(const <String>{});
        }
      } else if (type == 'presence' && _lifecycle.acceptsPresence) {
        _dispatch(RustPresenceInput.presenceFrame, eventGeneration: generation);
        _emit(rustOnlineDeviceIds(decoded));
      } else if (type == 'error') {
        _handleTransportFailure(generation, channel);
      }
    } catch (_) {
      // The fallback channel must never affect recording.
    }
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    final generation = _lifecycle.generation;
    _heartbeatTimer = Timer.periodic(_heartbeatInterval, (_) {
      _dispatch(RustPresenceInput.heartbeatTimer, eventGeneration: generation);
    });
  }

  void _sendHeartbeat() {
    final channel = _channel;
    final generation = _lifecycle.generation;
    if (channel == null || !_owns(generation, channel)) return;
    try {
      channel.sink.add(jsonEncode(const {'type': 'heartbeat'}));
    } catch (_) {
      _handleTransportFailure(generation, channel);
    }
  }

  void _emit(Set<String> onlineDeviceIds) {
    if (_snapshots.isClosed) return;
    _snapshots.add(
      rustPresenceSnapshot(
        connected: _lifecycle.acceptsPresence,
        onlineDeviceIds: onlineDeviceIds,
      ),
    );
  }

  bool _owns(int generation, WebSocketChannel channel) =>
      generation == _lifecycle.generation && identical(_channel, channel);

  void _handleTransportFailure(int generation, WebSocketChannel channel) {
    if (!_owns(generation, channel)) return;
    _dispatch(RustPresenceInput.transportFailed, eventGeneration: generation);
    _emit(const <String>{});
  }

  void _scheduleReconnect() {
    if (_lifecycle.phase != RustPresencePhase.waitingToRetry ||
        _config == null) {
      return;
    }
    final generation = _lifecycle.generation;
    final delay = _lifecycle.reconnectDelay;
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(delay, () {
      _dispatch(RustPresenceInput.retryTimer, eventGeneration: generation);
    });
  }

  void _closeTransport() {
    _opening = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    final subscription = _subscription;
    _subscription = null;
    final channel = _channel;
    _channel = null;
    if (subscription != null) {
      unawaited(subscription.cancel());
    }
    if (channel != null) {
      unawaited(channel.sink.close());
    }
  }
}
