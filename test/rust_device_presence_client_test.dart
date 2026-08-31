import 'dart:async';
import 'dart:convert';

import 'package:audio_dashcam/src/models/app_config.dart';
import 'package:audio_dashcam/src/models/cloud_secrets.dart';
import 'package:audio_dashcam/src/services/rust_device_presence_client.dart';
import 'package:audio_dashcam/src/services/rust_presence_lifecycle.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

const _configA = AppConfig(
  deviceId: 'device-a',
  backendBaseUrl: 'https://api-a.example.test',
);
const _configB = AppConfig(
  deviceId: 'device-a',
  backendBaseUrl: 'https://api-b.example.test',
);
const _secretsA = CloudSecrets(backendDeviceToken: 'token-a');
const _secretsB = CloudSecrets(backendDeviceToken: 'token-b');

Future<void> _flushAsyncCallbacks() => Future<void>.delayed(Duration.zero);

class _FakePresenceChannel implements RustPresenceChannel {
  final Completer<void> readyCompleter = Completer<void>();
  final StreamController<dynamic> inbound = StreamController<dynamic>();
  final List<Object> sent = <Object>[];
  int closeCalls = 0;

  @override
  Future<void> get ready => readyCompleter.future;

  @override
  Stream<dynamic> get stream => inbound.stream;

  @override
  void add(Object data) => sent.add(data);

  @override
  Future<void> close() async {
    closeCalls += 1;
    if (!inbound.isClosed) {
      await inbound.close();
    }
  }
}

void main() {
  test('builds a secure Rust device presence websocket URL', () {
    final uri = RustDevicePresenceClient.presenceUri(
      const AppConfig(
        deviceId: 'device-a',
        backendBaseUrl: 'https://api.sonusauris.app/base',
      ),
    );

    expect(uri.scheme, 'wss');
    expect(uri.host, 'api.sonusauris.app');
    expect(uri.path, '/base/api/mobile/v1/devices/presence');
    expect(uri.query, isEmpty);
    expect(uri.hasFragment, isFalse);
    expect(uri.toString(), isNot(endsWith('#')));
  });

  test('rejects insecure non-loopback Rust presence endpoints', () {
    expect(
      () => RustDevicePresenceClient.presenceUri(
        const AppConfig(
          deviceId: 'device-a',
          backendBaseUrl: 'http://api.example.test',
        ),
      ),
      throwsFormatException,
    );
  });

  test('parses bounded online device IDs from Rust presence frames', () {
    expect(
      rustOnlineDeviceIds({
        'type': 'presence',
        'onlineDeviceIds': ['a', 'b', '', 7, 'a'],
      }),
      {'a', 'b'},
    );
    expect(rustOnlineDeviceIds({'type': 'ready'}), isEmpty);
  });

  test(
    'stale ready, error, and done callbacks cannot mutate a newer socket',
    () async {
      final channels = <_FakePresenceChannel>[];
      final client = RustDevicePresenceClient(
        channelFactory: (_) {
          final channel = _FakePresenceChannel();
          channels.add(channel);
          return channel;
        },
      );

      client.connect(config: _configA, secrets: _secretsA);
      final first = channels.single;
      final firstGeneration = client.lifecycle.generation;

      client.connect(config: _configB, secrets: _secretsB);
      final second = channels.last;
      expect(first.closeCalls, 1);
      expect(client.lifecycle.generation, greaterThan(firstGeneration));
      expect(client.lifecycle.phase, RustPresencePhase.connecting);

      first.readyCompleter.completeError(StateError('late failure'));
      await _flushAsyncCallbacks();
      expect(client.lifecycle.phase, RustPresencePhase.connecting);
      expect(identical(channels.last, second), isTrue);
      expect(second.closeCalls, 0);
      expect(second.sent, isEmpty);

      second.readyCompleter.complete();
      await _flushAsyncCallbacks();
      expect(client.lifecycle.phase, RustPresencePhase.authenticating);
      expect(second.sent, hasLength(1));
      expect(jsonDecode(second.sent.single as String), {
        'type': 'authenticate',
        'deviceToken': 'token-b',
      });

      second.inbound.add(jsonEncode(const {'type': 'presence'}));
      await _flushAsyncCallbacks();
      expect(client.lifecycle.phase, RustPresencePhase.authenticating);
      second.inbound.add(jsonEncode(const {'type': 'ready'}));
      await _flushAsyncCallbacks();
      expect(client.lifecycle.phase, RustPresencePhase.connected);

      await client.dispose();
      expect(client.lifecycle.phase, RustPresencePhase.closed);
      expect(second.closeCalls, 1);
    },
  );

  test('only the current generation schedules bounded retry', () {
    fakeAsync((async) {
      final channels = <_FakePresenceChannel>[];
      final client = RustDevicePresenceClient(
        channelFactory: (_) {
          final channel = _FakePresenceChannel();
          channels.add(channel);
          return channel;
        },
      );

      client.connect(config: _configA, secrets: _secretsA);
      channels.single.readyCompleter.completeError(StateError('unavailable'));
      async.flushMicrotasks();
      expect(client.lifecycle.phase, RustPresencePhase.waitingToRetry);
      expect(client.lifecycle.retryAttempt, 1);
      expect(client.lifecycle.reconnectDelay, const Duration(seconds: 1));
      expect(async.nonPeriodicTimerCount, 1);

      final waitingGeneration = client.lifecycle.generation;
      client.connect(config: _configB, secrets: _secretsB);
      expect(client.lifecycle.phase, RustPresencePhase.connecting);
      expect(client.lifecycle.generation, greaterThan(waitingGeneration));
      final replacementCount = channels.length;

      async.elapse(const Duration(seconds: 1));
      expect(client.lifecycle.phase, RustPresencePhase.connecting);
      expect(channels, hasLength(replacementCount));
      expect(channels.last.closeCalls, 0);

      unawaited(client.dispose());
      async.flushMicrotasks();
      expect(client.lifecycle.phase, RustPresencePhase.closed);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('close is terminal until an explicit new configuration', () {
    fakeAsync((async) {
      final channel = _FakePresenceChannel();
      final client = RustDevicePresenceClient(channelFactory: (_) => channel);

      client.connect(config: _configA, secrets: _secretsA);
      channel.readyCompleter.complete();
      async.flushMicrotasks();
      channel.inbound.add(jsonEncode(const {'type': 'ready'}));
      async.flushMicrotasks();
      expect(client.lifecycle.phase, RustPresencePhase.connected);
      expect(async.periodicTimerCount, 1);

      final sentBeforeClose = channel.sent.length;
      client.close();
      expect(client.lifecycle.phase, RustPresencePhase.closed);
      expect(async.pendingTimers, isEmpty);
      async.elapse(const Duration(minutes: 2));
      expect(channel.sent, hasLength(sentBeforeClose));

      unawaited(client.dispose());
      async.flushMicrotasks();
      expect(client.lifecycle.phase, RustPresencePhase.closed);
      expect(async.pendingTimers, isEmpty);
    });
  });

  test('connection snapshots are explicit values, not a stored flag', () {
    expect(rustPresenceSnapshot(connected: true).connected, isTrue);
    expect(
      sameRustPresence(
        rustPresenceSnapshot(connected: false),
        rustPresenceSnapshot(connected: false),
      ),
      isTrue,
    );
    expect(
      sameRustPresence(
        rustPresenceSnapshot(connected: false),
        rustPresenceSnapshot(connected: true),
      ),
      isFalse,
    );
    expect(
      sameRustPresence(
        rustPresenceSnapshot(connected: true, onlineDeviceIds: {'a'}),
        rustPresenceSnapshot(connected: true, onlineDeviceIds: {'a'}),
      ),
      isTrue,
    );
  });
}
