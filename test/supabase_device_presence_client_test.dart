// Covers the Supabase presence Realtime client: the pure payload decoders
// (`presenceRefsFromState` / `applyPresenceDiff`, unchanged from the original
// suite) plus the behaviour of the long-lived socket itself — the presence
// phx_join handshake, `track`, the 25s `phoenix` heartbeat, the roster
// updates, the bounded exponential reconnect backoff, and teardown.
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
//   * DEFECT-4  (F4) the `channel.ready` future of a superseded socket is
//               never detached, so its late failure tears down the live
//               successor socket.
import 'package:audio_dashcam/src/models/app_config.dart';
import 'package:audio_dashcam/src/services/supabase_device_presence_client.dart';
import 'package:audio_dashcam/src/services/supabase_telemetry_realtime_client.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_web_socket_channel.dart';

const _config = AppConfig(
  deviceId: 'device-a',
  supabaseUrl: 'https://proj.supabase.co',
  supabaseAnonKey: 'anon-key',
);

const _userId = 'user-1';
const _deviceId = 'device-a';
const _topic = 'realtime:device_presence:$_userId';

/// The frame Realtime sends back for an accepted presence `phx_join`.
const _joinAccepted = <String, Object?>{
  'topic': _topic,
  'event': 'phx_reply',
  'ref': '1',
  'join_ref': '1',
  'payload': <String, Object?>{
    'status': 'ok',
    'response': <String, Object?>{'postgres_changes': <Object?>[]},
  },
};

Map<String, Object?> _presenceState(Map<String, List<String>> deviceRefs) {
  return <String, Object?>{
    'topic': _topic,
    'event': 'presence_state',
    'payload': <String, Object?>{
      for (final entry in deviceRefs.entries)
        entry.key: <String, Object?>{
          'metas': <Object?>[
            for (final ref in entry.value) <String, Object?>{'phx_ref': ref},
          ],
        },
    },
  };
}

SupabaseDevicePresenceClient _connect(
  FakeWebSocketTransport transport, {
  String accessToken = 'jwt',
  String deviceId = _deviceId,
}) {
  final client = SupabaseDevicePresenceClient(
    channelFactory: transport.connect,
  );
  client.connect(
    config: _config,
    accessToken: accessToken,
    userId: _userId,
    deviceId: deviceId,
    platform: ' iOS ',
  );
  return client;
}

void main() {
  test('realtime websocket URL never contains a fragment delimiter', () {
    final uri = SupabaseTelemetryRealtimeClient.realtimeUri(
      const AppConfig(
        deviceId: 'device-a',
        supabaseUrl: 'http://127.0.0.1:54321',
        supabaseAnonKey: 'sb_publishable_test',
      ),
    );

    expect(uri.scheme, 'ws');
    expect(uri.path, '/realtime/v1/websocket');
    expect(uri.queryParameters['apikey'], 'sb_publishable_test');
    expect(uri.hasFragment, isFalse);
    expect(uri.toString(), isNot(endsWith('#')));
  });

  test('presence state maps device keys and ignores malformed entries', () {
    final state = presenceRefsFromState({
      'device-a': {
        'metas': [
          {'phx_ref': 'a1', 'platform': 'ios'},
          {'phx_ref': 'a2', 'platform': 'ios'},
        ],
      },
      'device-b': {
        'metas': [
          {'phx_ref': 'b1'},
        ],
      },
      'broken': {'metas': 'not-a-list'},
    });

    expect(state, {
      'device-a': {'a1', 'a2'},
      'device-b': {'b1'},
    });
  });

  test('presence diff keeps a device online until its final socket leaves', () {
    final state = <String, Set<String>>{
      'device-a': {'a1', 'a2'},
    };

    applyPresenceDiff(state, {
      'joins': {
        'device-b': {
          'metas': [
            {'phx_ref': 'b1'},
          ],
        },
      },
      'leaves': {
        'device-a': {
          'metas': [
            {'phx_ref': 'a1'},
          ],
        },
      },
    });
    expect(state, {
      'device-a': {'a2'},
      'device-b': {'b1'},
    });

    applyPresenceDiff(state, {
      'joins': const {},
      'leaves': {
        'device-a': {
          'metas': [
            {'phx_ref': 'a2'},
          ],
        },
      },
    });
    expect(state.keys, {'device-b'});
  });

  group('connect and join handshake', () {
    test('sends a private presence phx_join keyed by the device id', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _connect(transport);
        async.flushMicrotasks();

        expect(transport.openCount, 1);
        expect(
          transport.requestedUris.single,
          SupabaseTelemetryRealtimeClient.realtimeUri(_config),
        );

        final join = transport.last.decodedFrames.single;
        expect(join['topic'], _topic);
        expect(join['event'], 'phx_join');
        expect(join['ref'], '1');
        expect(
          join['join_ref'],
          '1',
          reason: 'join_ref must equal its own ref',
        );

        final payload = join['payload'] as Map<String, dynamic>;
        expect(payload['access_token'], 'jwt');
        final joinConfig = payload['config'] as Map<String, dynamic>;
        expect(joinConfig['private'], isTrue);
        expect(joinConfig['presence'], {'enabled': true, 'key': _deviceId});
        expect(joinConfig['postgres_changes'], isEmpty);
        expect(joinConfig['broadcast'], {'ack': false, 'self': false});

        expect(client.isConnected, isFalse);
        client.close();
      });
    });

    test('blank credentials close instead of opening a socket', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseDevicePresenceClient(
          channelFactory: transport.connect,
        );

        client.connect(
          config: _config,
          accessToken: '  ',
          userId: _userId,
          deviceId: _deviceId,
          platform: 'ios',
        );
        client.connect(
          config: _config,
          accessToken: 'jwt',
          userId: _userId,
          deviceId: '  ',
          platform: 'ios',
        );
        async.flushMicrotasks();

        expect(transport.openCount, 0);
        async.elapse(const Duration(minutes: 5));
        expect(transport.openCount, 0, reason: 'no reconnect is scheduled');
      });
    });

    test('a repeat connect with identical credentials reuses the socket', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _connect(transport);
        client.connect(
          config: _config,
          accessToken: 'jwt',
          userId: _userId,
          deviceId: _deviceId,
          platform: 'ios',
        );
        async.flushMicrotasks();

        expect(transport.openCount, 1);
        expect(transport.last.decodedFrames, hasLength(1));
        client.close();
      });
    });

    test('joining tracks this device and emits a connected snapshot', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseDevicePresenceClient(
          channelFactory: transport.connect,
        );
        final snapshots = <DevicePresenceSnapshot>[];
        final subscription = client.snapshots.listen(snapshots.add);

        client.connect(
          config: _config,
          accessToken: 'jwt',
          userId: _userId,
          deviceId: _deviceId,
          platform: ' iOS ',
        );
        transport.last.emitJson(_joinAccepted);
        async.flushMicrotasks();

        expect(client.isConnected, isTrue);
        final frames = transport.last.decodedFrames;
        expect(frames, hasLength(2), reason: 'phx_join then presence track');

        final track = frames.last;
        expect(track['event'], 'presence');
        expect(track['topic'], _topic);
        expect(track['ref'], '2');
        expect(track['join_ref'], '1', reason: 'track rides the join epoch');

        final envelope = track['payload'] as Map<String, dynamic>;
        expect(envelope['type'], 'presence');
        expect(envelope['event'], 'track');
        final meta = envelope['payload'] as Map<String, dynamic>;
        expect(meta['device_id'], _deviceId);
        expect(meta['platform'], 'ios', reason: 'platform is normalized');
        expect(DateTime.parse(meta['online_at'] as String).isUtc, isTrue);

        expect(snapshots.last.connected, isTrue);
        expect(
          snapshots.last.onlineDeviceIds,
          isEmpty,
          reason: 'the roster arrives with presence_state',
        );
        expect(snapshots.last.syncedAtUtc, isNotNull);

        client.close();
        subscription.cancel();
      });
    });

    test('a duplicate ok reply does not re-track the device', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _connect(transport);
        transport.last.emitJson(_joinAccepted);
        async.flushMicrotasks();
        expect(transport.last.decodedFrames, hasLength(2));

        transport.last.emitJson(_joinAccepted);
        async.flushMicrotasks();

        expect(
          transport.last.decodedFrames,
          hasLength(2),
          reason: 'the !_joined guard suppresses a second track',
        );
        client.close();
      });
    });

    test('malformed frames never drop the socket', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _connect(transport);
        final channel = transport.last;
        channel.emitRaw('}{ not json');
        channel.emitRaw(const <int>[1, 2, 3]);
        channel.emitJson(const {'event': 'presence_state', 'payload': 7});
        async.flushMicrotasks();

        expect(channel.hasListener, isTrue);
        expect(channel.sinkClosed, isFalse);
        expect(client.isConnected, isFalse);
        client.close();
      });
    });
  });

  group('presence roster', () {
    test('presence_state replaces the roster and emits it', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseDevicePresenceClient(
          channelFactory: transport.connect,
        );
        final snapshots = <DevicePresenceSnapshot>[];
        final subscription = client.snapshots.listen(snapshots.add);

        client.connect(
          config: _config,
          accessToken: 'jwt',
          userId: _userId,
          deviceId: _deviceId,
          platform: 'ios',
        );
        transport.last.emitJson(_joinAccepted);
        transport.last.emitJson(
          _presenceState(const {
            'device-a': ['a1'],
            'device-b': ['b1', 'b2'],
          }),
        );
        async.flushMicrotasks();

        expect(snapshots.last.onlineDeviceIds, {'device-a', 'device-b'});
        expect(snapshots.last.connected, isTrue);
        expect(snapshots.last.isOnline('device-b'), isTrue);
        expect(snapshots.last.isOnline('device-z'), isFalse);

        client.close();
        subscription.cancel();
      });
    });

    test('presence_diff keeps a device until its last connection leaves', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseDevicePresenceClient(
          channelFactory: transport.connect,
        );
        final snapshots = <DevicePresenceSnapshot>[];
        final subscription = client.snapshots.listen(snapshots.add);

        client.connect(
          config: _config,
          accessToken: 'jwt',
          userId: _userId,
          deviceId: _deviceId,
          platform: 'ios',
        );
        transport.last.emitJson(_joinAccepted);
        transport.last.emitJson(
          _presenceState(const {
            'device-b': ['b1', 'b2'],
          }),
        );
        transport.last.emitJson(const {
          'topic': _topic,
          'event': 'presence_diff',
          'payload': {
            'joins': <String, Object?>{},
            'leaves': {
              'device-b': {
                'metas': [
                  {'phx_ref': 'b1'},
                ],
              },
            },
          },
        });
        async.flushMicrotasks();
        expect(snapshots.last.onlineDeviceIds, {'device-b'});

        transport.last.emitJson(const {
          'topic': _topic,
          'event': 'presence_diff',
          'payload': {
            'joins': <String, Object?>{},
            'leaves': {
              'device-b': {
                'metas': [
                  {'phx_ref': 'b2'},
                ],
              },
            },
          },
        });
        async.flushMicrotasks();
        expect(snapshots.last.onlineDeviceIds, isEmpty);

        client.close();
        subscription.cancel();
      });
    });

    test('a dropped socket clears the roster and reports disconnected', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseDevicePresenceClient(
          channelFactory: transport.connect,
        );
        final snapshots = <DevicePresenceSnapshot>[];
        final subscription = client.snapshots.listen(snapshots.add);

        client.connect(
          config: _config,
          accessToken: 'jwt',
          userId: _userId,
          deviceId: _deviceId,
          platform: 'ios',
        );
        transport.last.emitJson(_joinAccepted);
        transport.last.emitJson(
          _presenceState(const {
            'device-b': ['b1'],
          }),
        );
        async.flushMicrotasks();
        expect(snapshots.last.onlineDeviceIds, {'device-b'});

        final channel = transport.last;
        channel.emitJson(const {
          'topic': _topic,
          'event': 'phx_error',
          'payload': <String, Object?>{},
        });
        async.flushMicrotasks();

        expect(client.isConnected, isFalse);
        expect(snapshots.last.connected, isFalse);
        expect(snapshots.last.onlineDeviceIds, isEmpty);
        expect(channel.sinkClosed, isTrue);
        expect(channel.hasListener, isFalse);

        async.elapse(const Duration(seconds: 1));
        expect(transport.openCount, 2, reason: 'phx_error retries');

        client.close();
        subscription.cancel();
      });
    });
  });

  group('heartbeat', () {
    test('heartbeats every 25 seconds on the phoenix topic', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _connect(transport);
        transport.last.emitJson(_joinAccepted);
        async.flushMicrotasks();
        expect(async.periodicTimerCount, 1);

        async.elapse(const Duration(seconds: 24));
        expect(transport.last.decodedFrames, hasLength(2));

        async.elapse(const Duration(seconds: 1));
        final beat = transport.last.decodedFrames.last;
        expect(beat['event'], 'heartbeat');
        expect(
          beat['topic'],
          'phoenix',
          reason: 'socket-level heartbeats are not channel scoped',
        );
        expect(beat['payload'], isEmpty);
        expect(
          beat.containsKey('join_ref'),
          isFalse,
          reason: 'the null-aware entry omits join_ref entirely',
        );

        async.elapse(const Duration(seconds: 25));
        expect(
          transport.last.decodedFrames.where(
            (frame) => frame['event'] == 'heartbeat',
          ),
          hasLength(2),
        );
        client.close();
      });
    });

    test('close() stops the heartbeat', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _connect(transport);
        transport.last.emitJson(_joinAccepted);
        async.flushMicrotasks();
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
        final client = _connect(transport);
        async.flushMicrotasks();

        const expectedSeconds = <int>[1, 2, 4, 8, 16, 32, 60, 60];
        for (var i = 0; i < expectedSeconds.length; i++) {
          expect(transport.openCount, i + 1, reason: 'socket ${i + 1} is open');
          transport.last.emitError();
          async.flushMicrotasks();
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

    test('a successful join resets the backoff to the one second floor', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _connect(transport);
        for (final seconds in const <int>[1, 2]) {
          transport.last.emitError();
          async.flushMicrotasks();
          async.elapse(Duration(seconds: seconds));
        }
        expect(transport.openCount, 3);

        transport.last.emitJson(_joinAccepted);
        async.flushMicrotasks();
        transport.last.emitError();
        async.flushMicrotasks();

        async.elapse(const Duration(seconds: 1));
        expect(
          transport.openCount,
          4,
          reason: 'the exponent was reset on join',
        );
        client.close();
      });
    });

    test(
      'close() resets the backoff exponent for the next session',
      () {
        fakeAsync((async) {
          final transport = FakeWebSocketTransport();
          final client = _connect(transport);
          for (final seconds in const <int>[1, 2, 4]) {
            transport.last.emitError();
            async.flushMicrotasks();
            async.elapse(Duration(seconds: seconds));
          }
          expect(transport.openCount, 4);

          client.close();
          client.connect(
            config: _config,
            accessToken: 'jwt',
            userId: _userId,
            deviceId: _deviceId,
            platform: ' iOS ',
          );
          async.flushMicrotasks();
          expect(transport.openCount, 5);

          transport.last.emitError();
          async.flushMicrotasks();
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
        final client = _connect(transport);
        for (final seconds in const <int>[1, 2, 4]) {
          transport.last.emitError();
          async.flushMicrotasks();
          async.elapse(Duration(seconds: seconds));
        }
        expect(transport.openCount, 4);

        client.close();
        client.connect(
          config: _config,
          accessToken: 'jwt',
          userId: _userId,
          deviceId: _deviceId,
          platform: ' iOS ',
        );
        async.flushMicrotasks();
        expect(transport.openCount, 5);

        transport.last.emitError();
        async.flushMicrotasks();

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
          final client = _connect(transport);
          final channel = transport.last;

          channel.emitError();
          async.flushMicrotasks();
          channel.failReady();
          async.flushMicrotasks();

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
        final client = _connect(transport);
        final channel = transport.last;
        channel.emitError();
        async.flushMicrotasks();
        channel.failReady();
        async.flushMicrotasks();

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
      'a superseded ready future never tears down the live socket',
      () {
        fakeAsync((async) {
          final transport = FakeWebSocketTransport();
          final client = _connect(transport, accessToken: 'jwt-1');
          final orphan = transport.last;
          expect(orphan.readyCompleted, isFalse);

          client.connect(
            config: _config,
            accessToken: 'jwt-2',
            userId: _userId,
            deviceId: _deviceId,
            platform: ' iOS ',
          );
          async.flushMicrotasks();
          expect(transport.openCount, 2);
          final live = transport.last;
          live.emitJson(_joinAccepted);
          async.flushMicrotasks();
          expect(client.isConnected, isTrue);

          orphan.failReady();
          async.flushMicrotasks();

          expect(
            client.isConnected,
            isTrue,
            reason: 'a dead epoch must not disconnect the live socket',
          );
          expect(live.sinkClosed, isFalse);
          expect(live.hasListener, isTrue);
          async.elapse(const Duration(minutes: 2));
          expect(transport.openCount, 2, reason: 'no spurious reconnect');
          client.close();
        });
      },
      skip:
          'known defect (DEFECT-4 / F4): _open() attaches '
          'channel.ready.then(onError: _handleDisconnect) with no epoch check '
          'and _closeChannel() cannot detach it, so a superseded handshake '
          'failure kills the current socket. Fix: capture the channel and '
          'return unless identical(_channel, channel).',
    );

    test('current: a superseded ready failure tears down the live socket', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _connect(transport, accessToken: 'jwt-1');
        final orphan = transport.last;
        client.connect(
          config: _config,
          accessToken: 'jwt-2',
          userId: _userId,
          deviceId: _deviceId,
          platform: ' iOS ',
        );
        async.flushMicrotasks();
        final live = transport.last;
        live.emitJson(_joinAccepted);
        async.flushMicrotasks();
        expect(client.isConnected, isTrue);

        orphan.failReady();
        async.flushMicrotasks();

        // TODO(DEFECT-4): the orphaned ready error runs _handleDisconnect()
        // against whatever channel is current, killing the healthy socket.
        expect(client.isConnected, isFalse, reason: 'defect: live socket lost');
        expect(live.sinkClosed, isTrue, reason: 'defect: live socket closed');
        async.elapse(const Duration(seconds: 1));
        expect(transport.openCount, 3, reason: 'defect: needless reconnect');
        client.close();
      });
    });
  });

  group('teardown', () {
    test('close() closes the sink, cancels the subscription and leaves no '
        'timers', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _connect(transport);
        transport.last.emitJson(_joinAccepted);
        async.flushMicrotasks();
        final channel = transport.last;
        expect(channel.hasListener, isTrue);
        expect(async.periodicTimerCount, 1, reason: 'the heartbeat is armed');

        client.close();
        async.flushMicrotasks();

        expect(channel.sinkClosed, isTrue);
        expect(
          channel.hasListener,
          isFalse,
          reason: 'the stream subscription is cancelled',
        );
        expect(async.periodicTimerCount, 0);
        expect(async.nonPeriodicTimerCount, 0);
        expect(client.isConnected, isFalse);

        async.elapse(const Duration(minutes: 5));
        expect(transport.openCount, 1, reason: 'close() ends reconnecting');
      });
    });

    test('close() cancels an armed reconnect timer', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = _connect(transport);
        transport.last.emitError();
        async.flushMicrotasks();
        expect(async.nonPeriodicTimerCount, 1, reason: 'a retry is armed');

        client.close();
        expect(async.nonPeriodicTimerCount, 0);
        async.elapse(const Duration(minutes: 5));
        expect(transport.openCount, 1);
      });
    });

    test('dispose() closes the snapshot stream', () async {
      final transport = FakeWebSocketTransport();
      final client = SupabaseDevicePresenceClient(
        channelFactory: transport.connect,
      );
      var done = false;
      final subscription = client.snapshots.listen(
        (_) {},
        onDone: () => done = true,
      );

      client.connect(
        config: _config,
        accessToken: 'jwt',
        userId: _userId,
        deviceId: _deviceId,
        platform: 'ios',
      );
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
