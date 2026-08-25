// Covers the Rust presence fallback client: the pure URL/payload helpers
// (unchanged from the original suite) plus the behaviour of the long-lived
// socket — endpoint resolution, the `authenticate` frame gated on
// `channel.ready`, the 25s heartbeat, the roster snapshots, the bounded
// exponential reconnect backoff, and teardown.
//
// Each known defect appears twice: a `skip:`ed test stating the behaviour the
// client *should* have (delete the `skip:` when the fix lands), and a live test
// pinning today's behaviour behind a `// TODO(DEFECT-n)` so a fix cannot land
// unnoticed.
//
// Expected to FAIL against the current code (currently skipped):
//   * DEFECT-1  `close()` never clears `_reconnectAttempt`, so a brand new
//               session inherits the previous session's backoff exponent.
//   * DEFECT-2  a single transport failure reported through both
//               `stream.onError` and `channel.ready`'s `onError` advances the
//               backoff exponent twice.
//   * DEFECT-3  `connect()` is not single-flight: two calls made while
//               `_endpointResolver.resolve(config)` is still in flight open
//               two sockets and the first is leaked (never closed, its
//               subscription never cancelled, unreachable from `close()`).
//   * DEFECT-4  (F4) `channel.ready`'s *error* callback has no epoch check
//               (unlike its success callback), so a superseded socket's late
//               handshake failure tears down the live successor socket.
import 'dart:async';

import 'package:audio_dashcam/src/models/app_config.dart';
import 'package:audio_dashcam/src/models/cloud_secrets.dart';
import 'package:audio_dashcam/src/services/backend_version_contract.dart';
import 'package:audio_dashcam/src/services/rust_device_presence_client.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support/fake_web_socket_channel.dart';

const _config = AppConfig(
  deviceId: 'device-a',
  backendBaseUrl: 'https://api.example.test',
);

const _secrets = CloudSecrets(backendDeviceToken: 'device-token');

const _compatibleHeaders = <String, String>{
  BackendVersionContract.serverServiceHeader:
      BackendVersionContract.expectedService,
  BackendVersionContract.serverSemverHeader: '0.1.0',
  BackendVersionContract.serverCalverHeader: '2026.08.14',
  BackendVersionContract.serverGitShaHeader: '0123456789abcdef',
  BackendVersionContract.serverProtocolMinHeader: '1',
  BackendVersionContract.serverProtocolMaxHeader: '1',
};

/// A stand-in for the `/api/v1/version` health probe the presence client runs
/// through [BackendEndpointResolver] before every socket it opens.
///
/// [probes] records each probe URL, [gate] holds the probe open so a test can
/// observe the window where `resolve()` is in flight, and [status] lets a test
/// change the health of the endpoint between attempts.
MockClient _versionServer({
  Completer<void>? gate,
  List<Uri>? probes,
  int Function()? status,
}) {
  return MockClient((request) async {
    probes?.add(request.url);
    if (gate != null) {
      await gate.future;
    }
    return http.Response(
      '{}',
      status?.call() ?? 200,
      headers: _compatibleHeaders,
    );
  });
}

/// Drains microtasks (and any zero-duration timer) without moving the clock,
/// which is what the client's `await resolve(config)` needs to make progress.
void _settle(FakeAsync async) => async.elapse(Duration.zero);

RustDevicePresenceClient _client(
  FakeWebSocketTransport transport, {
  Completer<void>? gate,
  List<Uri>? probes,
  int Function()? status,
}) {
  return RustDevicePresenceClient(
    channelFactory: transport.connect,
    httpClient: _versionServer(gate: gate, probes: probes, status: status),
  );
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

  group('connect and authenticate', () {
    test('resolves the backend, then opens one presence socket', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final probes = <Uri>[];
        final client = _client(transport, probes: probes);

        client.connect(config: _config, secrets: _secrets);
        expect(
          transport.openCount,
          0,
          reason: 'the endpoint probe runs before any socket is opened',
        );
        _settle(async);

        expect(probes.single.path, '/api/v1/version');
        expect(transport.openCount, 1);
        expect(
          transport.requestedUris.single,
          RustDevicePresenceClient.presenceUri(_config),
        );
        client.close();
      });
    });

    test('sends the authenticate frame only once the handshake is ready', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _client(transport);

        client.connect(config: _config, secrets: _secrets);
        _settle(async);
        expect(
          transport.last.sent,
          isEmpty,
          reason: 'nothing is written before channel.ready completes',
        );

        transport.last.completeReady();
        _settle(async);

        final frame = transport.last.decodedFrames.single;
        expect(frame['type'], 'authenticate');
        expect(frame['deviceToken'], 'device-token');
        final build = frame['client'] as Map<String, dynamic>;
        expect(build['semver'], SonusClientBuild.semver);
        expect(build['calver'], SonusClientBuild.calver);
        expect(build['gitSha'], SonusClientBuild.gitSha);
        expect(build['protocolMin'], SonusClientBuild.protocolMin);
        expect(build['protocolMax'], SonusClientBuild.protocolMax);
        client.close();
      });
    });

    test('blank credentials close instead of opening a socket', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final probes = <Uri>[];
        final client = _client(transport, probes: probes);

        client.connect(config: _config, secrets: const CloudSecrets());
        client.connect(
          config: const AppConfig(deviceId: 'device-a', backendBaseUrl: '  '),
          secrets: _secrets,
        );
        _settle(async);

        expect(probes, isEmpty, reason: 'no endpoint probe is even attempted');
        expect(transport.openCount, 0);
        async.elapse(const Duration(minutes: 5));
        expect(transport.openCount, 0, reason: 'no reconnect is scheduled');
      });
    });

    test('a repeat connect once the socket is open reuses it', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final probes = <Uri>[];
        final client = _client(transport, probes: probes);

        client.connect(config: _config, secrets: _secrets);
        _settle(async);
        expect(transport.openCount, 1);

        client.connect(config: _config, secrets: _secrets);
        _settle(async);

        expect(transport.openCount, 1);
        expect(probes, hasLength(1), reason: 'no redundant health probe');
        client.close();
      });
    });

    test(
      'concurrent connect() calls open at most one socket',
      () {
        fakeAsync((async) {
          final transport = FakeWebSocketTransport();
          final gate = Completer<void>();
          final client = _client(transport, gate: gate);

          // Both calls land while `await resolve(config)` is still pending —
          // the exact window an app hits when a config change and a session
          // refresh arrive together.
          client.connect(config: _config, secrets: _secrets);
          _settle(async);
          client.connect(config: _config, secrets: _secrets);
          _settle(async);
          expect(transport.openCount, 0, reason: 'still resolving');

          gate.complete();
          _settle(async);

          expect(
            transport.openCount,
            1,
            reason: 'connect() must be single-flight while resolving',
          );
          client.close();
          expect(transport.last.sinkClosed, isTrue);
        });
      },
      skip:
          'known defect (DEFECT-3): connect() only checks `_channel == null`, '
          'which stays null for the whole `await _endpointResolver.resolve()` '
          'window, so a second connect() starts a second open. The first '
          'socket is then overwritten by `_channel = channel` and leaked. Fix: '
          'guard _open() with an in-flight flag (or store the pending future) '
          'and reuse it.',
    );

    test(
      'current: concurrent connect() calls open two sockets and leak one',
      () {
        fakeAsync((async) {
          final transport = FakeWebSocketTransport();
          final gate = Completer<void>();
          final probes = <Uri>[];
          final client = _client(transport, gate: gate, probes: probes);

          client.connect(config: _config, secrets: _secrets);
          _settle(async);
          client.connect(config: _config, secrets: _secrets);
          _settle(async);
          expect(transport.openCount, 0, reason: 'still resolving');

          // TODO(DEFECT-3): both of these should be 1. `_channel` is null for
          // the whole resolve window, so the second connect() starts a second
          // open; `_channel = channel` then overwrites the first socket without
          // closing it and `_subscription = ...` drops its subscription.
          expect(probes, hasLength(2), reason: 'defect: two health probes');
          gate.complete();
          _settle(async);
          expect(transport.openCount, 2, reason: 'defect: two sockets');

          final leaked = transport.channels.first;
          expect(leaked.sinkClosed, isFalse, reason: 'defect: never closed');
          expect(
            leaked.hasListener,
            isTrue,
            reason: 'defect: its subscription is still live',
          );

          client.close();
          expect(transport.channels.last.sinkClosed, isTrue);
          expect(
            leaked.sinkClosed,
            isFalse,
            reason: 'defect: close() cannot reach the leaked socket',
          );
          expect(
            leaked.hasListener,
            isTrue,
            reason: 'defect: the leaked subscription outlives close()',
          );
        });
      },
    );

    test('an unavailable backend retries instead of throwing', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final probes = <Uri>[];
        var status = 503;
        final client = _client(transport, probes: probes, status: () => status);

        client.connect(config: _config, secrets: _secrets);
        _settle(async);
        expect(probes, hasLength(1));
        expect(transport.openCount, 0, reason: 'the probe failed');

        status = 200;
        async.elapse(const Duration(seconds: 1));
        expect(probes, hasLength(2), reason: 'the retry re-probes');
        expect(transport.openCount, 1, reason: 'the retry succeeds');
        client.close();
      });
    });
  });

  group('presence frames', () {
    test('a ready frame publishes a connected snapshot', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _client(transport);
        final snapshots = <RustPresenceSnapshot>[];
        final subscription = client.snapshots.listen(snapshots.add);

        client.connect(config: _config, secrets: _secrets);
        _settle(async);
        transport.last.completeReady();
        _settle(async);
        transport.last.emitJson(const {'type': 'ready'});
        _settle(async);

        expect(snapshots.last.connected, isTrue);
        expect(snapshots.last.onlineDeviceIds, isEmpty);
        expect(async.periodicTimerCount, 1, reason: 'the heartbeat is armed');

        client.close();
        subscription.cancel();
      });
    });

    test('a presence frame publishes the bounded device roster', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _client(transport);
        final snapshots = <RustPresenceSnapshot>[];
        final subscription = client.snapshots.listen(snapshots.add);

        client.connect(config: _config, secrets: _secrets);
        _settle(async);
        transport.last.emitJson(const {
          'type': 'presence',
          'onlineDeviceIds': <Object?>['device-a', 'device-b', '', 7],
        });
        _settle(async);

        expect(snapshots.last.connected, isTrue);
        expect(snapshots.last.onlineDeviceIds, {'device-a', 'device-b'});
        client.close();
        subscription.cancel();
      });
    });

    test('malformed frames never drop the socket', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _client(transport);

        client.connect(config: _config, secrets: _secrets);
        _settle(async);
        final channel = transport.last;
        channel.emitRaw('}{ not json');
        channel.emitRaw(const <int>[1, 2, 3]);
        channel.emitJson(const {'type': 'unknown'});
        _settle(async);

        expect(channel.hasListener, isTrue);
        expect(channel.sinkClosed, isFalse);
        client.close();
      });
    });
  });

  group('heartbeat', () {
    test('sends a heartbeat every 25 seconds once ready', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _client(transport);

        client.connect(config: _config, secrets: _secrets);
        _settle(async);
        transport.last.completeReady();
        _settle(async);
        transport.last.emitJson(const {'type': 'ready'});
        _settle(async);
        expect(
          transport.last.decodedFrames,
          hasLength(1),
          reason: 'authenticate only',
        );

        async.elapse(const Duration(seconds: 24));
        expect(transport.last.decodedFrames, hasLength(1));

        async.elapse(const Duration(seconds: 1));
        expect(transport.last.decodedFrames.last, {'type': 'heartbeat'});

        async.elapse(const Duration(seconds: 25));
        expect(
          transport.last.decodedFrames.where(
            (frame) => frame['type'] == 'heartbeat',
          ),
          hasLength(2),
        );
        client.close();
      });
    });

    test('close() stops the heartbeat', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _client(transport);

        client.connect(config: _config, secrets: _secrets);
        _settle(async);
        transport.last.emitJson(const {'type': 'ready'});
        _settle(async);
        async.elapse(const Duration(seconds: 25));

        final channel = transport.last;
        final framesAtClose = channel.sent.length;
        client.close();
        async.elapse(const Duration(minutes: 5));

        expect(channel.sent, hasLength(framesAtClose));
        expect(async.periodicTimerCount, 0);
      });
    });
  });

  group('reconnect backoff', () {
    test('doubles from one second up to a one minute ceiling', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _client(transport);

        client.connect(config: _config, secrets: _secrets);
        _settle(async);

        const expectedSeconds = <int>[1, 2, 4, 8, 16, 32, 60, 60];
        for (var i = 0; i < expectedSeconds.length; i++) {
          expect(transport.openCount, i + 1, reason: 'socket ${i + 1} is open');
          transport.last.emitError();
          _settle(async);
          expect(
            transport.openCount,
            i + 1,
            reason: 'a drop never reconnects synchronously',
          );

          final seconds = expectedSeconds[i];
          async.elapse(Duration(milliseconds: seconds * 1000 - 1));
          expect(
            transport.openCount,
            i + 1,
            reason: 'attempt ${i + 1} must wait the full ${seconds}s',
          );
          async.elapse(const Duration(milliseconds: 1));
          expect(
            transport.openCount,
            i + 2,
            reason: 'attempt ${i + 1} reconnects at ${seconds}s',
          );
        }

        client.close();
      });
    });

    test('a ready frame resets the backoff to the one second floor', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _client(transport);

        client.connect(config: _config, secrets: _secrets);
        _settle(async);
        for (final seconds in const <int>[1, 2]) {
          transport.last.emitError();
          _settle(async);
          async.elapse(Duration(seconds: seconds));
        }
        expect(transport.openCount, 3);

        transport.last.emitJson(const {'type': 'ready'});
        _settle(async);
        transport.last.emitError();
        _settle(async);

        async.elapse(const Duration(seconds: 1));
        expect(transport.openCount, 4, reason: 'the exponent was reset');
        client.close();
      });
    });

    test(
      'close() resets the backoff exponent for the next session',
      () {
        fakeAsync((async) {
          final transport = FakeWebSocketTransport();
          final client = _client(transport);

          client.connect(config: _config, secrets: _secrets);
          _settle(async);
          for (final seconds in const <int>[1, 2, 4]) {
            transport.last.emitError();
            _settle(async);
            async.elapse(Duration(seconds: seconds));
          }
          expect(transport.openCount, 4);

          client.close();
          client.connect(config: _config, secrets: _secrets);
          _settle(async);
          expect(transport.openCount, 5);

          transport.last.emitError();
          _settle(async);
          async.elapse(const Duration(seconds: 1));
          expect(
            transport.openCount,
            6,
            reason: 'a fresh session restarts at the one second floor',
          );
          client.close();
        });
      },
      skip:
          'known defect (DEFECT-1): close() sets _closed and tears the '
          'channel down but never resets _reconnectAttempt, so the next '
          'session inherits the old exponent. Fix: reset _reconnectAttempt = 0 '
          'in close().',
    );

    test('current: close() leaves the previous backoff exponent armed', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _client(transport);

        client.connect(config: _config, secrets: _secrets);
        _settle(async);
        for (final seconds in const <int>[1, 2, 4]) {
          transport.last.emitError();
          _settle(async);
          async.elapse(Duration(seconds: seconds));
        }
        expect(transport.openCount, 4);

        client.close();
        client.connect(config: _config, secrets: _secrets);
        _settle(async);
        expect(transport.openCount, 5);

        transport.last.emitError();
        _settle(async);

        // TODO(DEFECT-1): a brand new session waits 2^3 = 8s instead of the 1s
        // floor because _reconnectAttempt survived close(). When close()
        // resets it, expect 6 sockets after one second and delete the 7s wait.
        async.elapse(const Duration(seconds: 1));
        expect(transport.openCount, 5, reason: 'defect: the 1s floor is lost');
        async.elapse(const Duration(seconds: 7));
        expect(transport.openCount, 6, reason: 'defect: waited 8s, not 1s');
        client.close();
      });
    });

    test(
      'one failure reported on both error paths advances the exponent once',
      () {
        fakeAsync((async) {
          final transport = FakeWebSocketTransport();
          final client = _client(transport);

          client.connect(config: _config, secrets: _secrets);
          _settle(async);
          final channel = transport.last;

          channel.emitError();
          _settle(async);
          channel.failReady();
          _settle(async);

          async.elapse(const Duration(seconds: 1));
          expect(
            transport.openCount,
            2,
            reason: 'a single failure costs a single backoff step',
          );
          client.close();
        });
      },
      skip:
          'known defect (DEFECT-2): stream.onError and channel.ready both '
          'call the non-idempotent _handleDisconnect(), which advances '
          '_reconnectAttempt and re-arms the timer each time. Fix: make '
          '_handleDisconnect() ignore reports from a channel that is no longer '
          '_channel.',
    );

    test('current: a failure on both error paths doubles the backoff step', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _client(transport);

        client.connect(config: _config, secrets: _secrets);
        _settle(async);
        final channel = transport.last;
        channel.emitError();
        _settle(async);
        channel.failReady();
        _settle(async);

        // TODO(DEFECT-2): the second _handleDisconnect() cancels the armed 1s
        // timer and re-arms at 2^1 = 2s.
        async.elapse(const Duration(seconds: 1));
        expect(transport.openCount, 1, reason: 'defect: the 1s retry was lost');
        async.elapse(const Duration(seconds: 1));
        expect(transport.openCount, 2, reason: 'defect: retried at 2s');
        client.close();
      });
    });
  });

  group('epoch safety', () {
    test(
      'a superseded ready failure never tears down the live socket',
      () {
        fakeAsync((async) {
          final transport = FakeWebSocketTransport();
          final client = _client(transport);
          final snapshots = <RustPresenceSnapshot>[];
          final subscription = client.snapshots.listen(snapshots.add);

          // Socket A opens; its handshake is still pending.
          client.connect(config: _config, secrets: _secrets);
          _settle(async);
          final orphan = transport.last;
          expect(orphan.readyCompleted, isFalse);

          // A device-token rotation supersedes it with socket B, which comes up.
          client.connect(
            config: _config,
            secrets: const CloudSecrets(backendDeviceToken: 'device-token-2'),
          );
          _settle(async);
          expect(transport.openCount, 2);
          final live = transport.last;
          live.completeReady();
          _settle(async);
          live.emitJson(const {'type': 'ready'});
          _settle(async);
          expect(snapshots.last.connected, isTrue);

          // A's orphaned handshake finally fails. It belongs to a dead epoch.
          orphan.failReady();
          _settle(async);

          expect(
            snapshots.last.connected,
            isTrue,
            reason: 'a dead epoch must not disconnect the live socket',
          );
          expect(live.sinkClosed, isFalse);
          expect(live.hasListener, isTrue);
          async.elapse(const Duration(minutes: 2));
          expect(transport.openCount, 2, reason: 'no spurious reconnect');

          client.close();
          subscription.cancel();
        });
      },
      skip:
          'known defect (DEFECT-4 / F4): channel.ready\'s success callback '
          'checks `_channel != channel`, but its onError callback calls '
          '_handleDisconnect() unconditionally, so a superseded handshake '
          'failure kills the current socket. Fix: apply the same epoch check '
          'on the error path.',
    );

    test('current: a superseded ready failure tears down the live socket', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _client(transport);
        final snapshots = <RustPresenceSnapshot>[];
        final subscription = client.snapshots.listen(snapshots.add);

        client.connect(config: _config, secrets: _secrets);
        _settle(async);
        final orphan = transport.last;
        client.connect(
          config: _config,
          secrets: const CloudSecrets(backendDeviceToken: 'device-token-2'),
        );
        _settle(async);
        final live = transport.last;
        live.completeReady();
        _settle(async);
        live.emitJson(const {'type': 'ready'});
        _settle(async);
        expect(snapshots.last.connected, isTrue);

        orphan.failReady();
        _settle(async);

        // TODO(DEFECT-4): the orphaned ready error runs _handleDisconnect()
        // against whatever channel is current, killing the healthy socket.
        expect(
          snapshots.last.connected,
          isFalse,
          reason: 'defect: live socket lost',
        );
        expect(live.sinkClosed, isTrue, reason: 'defect: live socket closed');
        async.elapse(const Duration(seconds: 1));
        expect(transport.openCount, 3, reason: 'defect: needless reconnect');

        client.close();
        subscription.cancel();
      });
    });

    test('a superseded ready success does not write to the live socket', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _client(transport);

        client.connect(config: _config, secrets: _secrets);
        _settle(async);
        final orphan = transport.last;
        client.connect(
          config: _config,
          secrets: const CloudSecrets(backendDeviceToken: 'device-token-2'),
        );
        _settle(async);
        final live = transport.last;

        // The success path already carries the epoch check the error path
        // lacks, so this late handshake must be a no-op.
        orphan.completeReady();
        _settle(async);

        expect(orphan.sent, isEmpty);
        expect(live.sent, isEmpty);
        client.close();
      });
    });
  });

  group('teardown', () {
    test('close() closes the sink, cancels the subscription and leaves no '
        'timers', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _client(transport);

        client.connect(config: _config, secrets: _secrets);
        _settle(async);
        transport.last.completeReady();
        _settle(async);
        transport.last.emitJson(const {'type': 'ready'});
        _settle(async);
        final channel = transport.last;
        expect(channel.hasListener, isTrue);
        expect(async.periodicTimerCount, 1, reason: 'the heartbeat is armed');

        client.close();
        _settle(async);

        expect(channel.sinkClosed, isTrue);
        expect(
          channel.hasListener,
          isFalse,
          reason: 'the stream subscription is cancelled',
        );
        expect(async.periodicTimerCount, 0);
        expect(
          async.nonPeriodicTimerCount,
          0,
          reason: 'no reconnect and no probe timeout is left armed',
        );

        async.elapse(const Duration(minutes: 5));
        expect(transport.openCount, 1, reason: 'close() ends reconnecting');
      });
    });

    test('close() cancels an armed reconnect timer', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _client(transport);

        client.connect(config: _config, secrets: _secrets);
        _settle(async);
        transport.last.emitError();
        _settle(async);
        expect(async.nonPeriodicTimerCount, 1, reason: 'a retry is armed');

        client.close();
        expect(async.nonPeriodicTimerCount, 0);
        async.elapse(const Duration(minutes: 5));
        expect(transport.openCount, 1);
      });
    });

    test('dispose() closes the snapshot stream', () async {
      final transport = FakeWebSocketTransport();
      final client = RustDevicePresenceClient(
        channelFactory: transport.connect,
        httpClient: _versionServer(),
      );
      var done = false;
      final subscription = client.snapshots.listen(
        (_) {},
        onDone: () => done = true,
      );

      client.connect(config: _config, secrets: _secrets);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(transport.openCount, 1);
      final channel = transport.last;

      await client.dispose();
      await Future<void>.delayed(Duration.zero);

      expect(done, isTrue);
      expect(channel.sinkClosed, isTrue);
      expect(channel.hasListener, isFalse);
      await subscription.cancel();
    });
  });
}
