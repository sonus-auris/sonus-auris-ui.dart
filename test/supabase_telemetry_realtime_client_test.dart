// Behavioural coverage for the long-lived Supabase telemetry Realtime socket:
// the phx_join handshake, the queued-event flush, the 25s heartbeat, the
// bounded exponential reconnect backoff, and teardown/leak behaviour.
//
// Every known defect is encoded twice: once as a `skip:`ed test that states the
// behaviour the client *should* have (delete the `skip:` when the fix lands),
// and once as a live test that pins today's behaviour behind a
// `// TODO(DEFECT-n)` so the fix cannot land unnoticed. Nothing in this file
// passes silently on broken behaviour.
//
// Expected to FAIL against the current code (currently skipped):
//   * DEFECT-1  `close()` never clears `_reconnectAttempt`, so a brand new
//               session inherits the previous session's backoff exponent.
//   * DEFECT-2  a single transport failure reported through both
//               `stream.onError` and `channel.ready`'s `onError` calls
//               `_handleDisconnect()` twice and advances the exponent twice.
//   * DEFECT-4  (F4) the `channel.ready` future of a superseded socket is
//               never detached, so its late failure tears down the live
//               successor socket.
//   * DEFECT-5  `publish()` calls `_open()` directly whenever `_channel` is
//               null, cancelling the scheduled reconnect and defeating the
//               backoff completely.
import 'package:audio_dashcam/src/models/app_config.dart';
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
const _topic = 'client_telemetry:$_userId';

/// The frame Realtime sends back for an accepted `phx_join`.
const _joinAccepted = <String, Object?>{
  'topic': _topic,
  'event': 'phx_reply',
  'ref': '1',
  'payload': <String, Object?>{
    'status': 'ok',
    'response': <String, Object?>{'postgres_changes': <Object?>[]},
  },
};

/// Unwraps `broadcast` -> `payload` -> `entry` from a written frame.
Map<String, dynamic> _broadcastEntry(Map<String, dynamic> frame) {
  final envelope = frame['payload'] as Map<String, dynamic>;
  final broadcast = envelope['payload'] as Map<String, dynamic>;
  return broadcast['entry'] as Map<String, dynamic>;
}

void main() {
  group('connect and join handshake', () {
    test('opens one socket at the Realtime URL and sends phx_join', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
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

        final payload = join['payload'] as Map<String, dynamic>;
        expect(payload['access_token'], 'jwt');
        final joinConfig = payload['config'] as Map<String, dynamic>;
        expect(joinConfig['private'], isTrue);
        expect(joinConfig['broadcast'], {'ack': false, 'self': false});

        expect(client.isConnected, isFalse, reason: 'not joined until replied');
        client.close();
      });
    });

    test('a repeat connect with identical credentials reuses the socket', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        async.flushMicrotasks();

        expect(transport.openCount, 1);
        expect(transport.last.decodedFrames, hasLength(1));
        client.close();
      });
    });

    test('rotating the access token replaces the socket', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt-1', userId: _userId);
        final first = transport.last;
        client.connect(config: _config, accessToken: 'jwt-2', userId: _userId);
        async.flushMicrotasks();

        expect(transport.openCount, 2);
        expect(first.sinkClosed, isTrue, reason: 'the stale socket is closed');
        expect(first.hasListener, isFalse);

        final join = transport.last.decodedFrames.single;
        expect(
          (join['payload'] as Map<String, dynamic>)['access_token'],
          'jwt-2',
        );
        client.close();
      });
    });

    test('blank credentials close instead of opening a socket', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: '   ', userId: _userId);
        client.connect(config: _config, accessToken: 'jwt', userId: '  ');
        async.flushMicrotasks();

        expect(transport.openCount, 0);
        expect(client.isConnected, isFalse);
        async.elapse(const Duration(minutes: 5));
        expect(transport.openCount, 0, reason: 'no reconnect is scheduled');
      });
    });

    test('an ok phx_reply marks the client joined', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        transport.last.emitJson(_joinAccepted);
        async.flushMicrotasks();

        expect(client.isConnected, isTrue);
        client.close();
      });
    });

    test(
      'a rejected reply and malformed frames never mark the client joined',
      () {
        fakeAsync((async) {
          final transport = FakeWebSocketTransport();
          final client = SupabaseTelemetryRealtimeClient(
            channelFactory: transport.connect,
          );

          client.connect(config: _config, accessToken: 'jwt', userId: _userId);
          final channel = transport.last;
          channel.emitJson(const {
            'topic': _topic,
            'event': 'phx_reply',
            'payload': {
              'status': 'error',
              'response': {'reason': 'unauthorized'},
            },
          });
          channel.emitRaw('}{ not json');
          channel.emitRaw(const <int>[1, 2, 3]);
          channel.emitJson(const {
            'event': 'phx_reply',
            'payload': 'not-a-map',
          });
          async.flushMicrotasks();

          expect(client.isConnected, isFalse);
          expect(
            channel.hasListener,
            isTrue,
            reason: 'a bad frame must not drop the socket',
          );
          expect(channel.decodedFrames, hasLength(1), reason: 'join only');
          client.close();
        });
      },
    );
  });

  group('queued events', () {
    test('events published before the join flush in order once joined', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        client.publish(const {'message': 'first'});
        client.publish(const {'message': 'second'});
        async.flushMicrotasks();

        expect(
          transport.openCount,
          1,
          reason: 'publish reuses the open socket',
        );
        expect(
          transport.last.decodedFrames,
          hasLength(1),
          reason: 'queued while unjoined',
        );

        transport.last.emitJson(_joinAccepted);
        async.flushMicrotasks();

        final frames = transport.last.decodedFrames;
        expect(frames, hasLength(3));
        expect(frames[1]['event'], 'broadcast');
        expect(frames[1]['topic'], _topic);
        expect(
          (frames[1]['payload'] as Map<String, dynamic>)['event'],
          'telemetry',
        );
        expect(
          ((frames[1]['payload'] as Map<String, dynamic>)['payload']
              as Map<String, dynamic>)['schema'],
          'sonus_client_log_entries.v1',
        );
        expect(_broadcastEntry(frames[1])['message'], 'first');
        expect(_broadcastEntry(frames[2])['message'], 'second');
        client.close();
      });
    });

    test('the replay buffer keeps only the newest 200 events', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        for (var i = 0; i < 250; i++) {
          client.publish({'index': i});
        }
        transport.last.emitJson(_joinAccepted);
        async.flushMicrotasks();

        final frames = transport.last.decodedFrames;
        expect(frames, hasLength(201), reason: 'join + 200 bounded replays');
        expect(
          _broadcastEntry(frames[1])['index'],
          50,
          reason: 'the oldest 50 are dropped',
        );
        expect(_broadcastEntry(frames.last)['index'], 249);
        client.close();
      });
    });

    test('close() discards the replay buffer', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        client.publish(const {'message': 'dropped'});
        client.close();

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        transport.last.emitJson(_joinAccepted);
        async.flushMicrotasks();

        expect(
          transport.last.decodedFrames,
          hasLength(1),
          reason: 'join only; the buffer was cleared',
        );
        client.close();
      });
    });

    test('publishing after the join writes straight through', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        transport.last.emitJson(_joinAccepted);
        async.flushMicrotasks();
        client.publish(const {'message': 'live'});

        final frames = transport.last.decodedFrames;
        expect(frames, hasLength(2));
        expect(frames.last['event'], 'broadcast');
        expect(frames.last['ref'], '2', reason: 'refs are monotonic');
        expect(_broadcastEntry(frames.last)['message'], 'live');
        client.close();
      });
    });
  });

  group('heartbeat', () {
    test('sends a heartbeat every 25 seconds once joined', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        transport.last.emitJson(_joinAccepted);
        async.flushMicrotasks();
        expect(async.periodicTimerCount, 1);

        async.elapse(const Duration(seconds: 24));
        expect(
          transport.last.decodedFrames,
          hasLength(1),
          reason: 'no heartbeat before the interval',
        );

        async.elapse(const Duration(seconds: 1));
        final beat = transport.last.decodedFrames.last;
        expect(beat['event'], 'heartbeat');
        expect(beat['topic'], _topic);
        expect(beat['payload'], isEmpty);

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
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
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
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        async.flushMicrotasks();

        // 2^0..2^5 then clamped by the one minute ceiling; the exponent itself
        // is clamped at 6 so the delay never grows past a minute.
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

    test('a clean server hang-up also schedules a reconnect', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        transport.last.emitJson(_joinAccepted);
        async.flushMicrotasks();
        expect(client.isConnected, isTrue);

        transport.last.emitDone();
        async.flushMicrotasks();
        expect(client.isConnected, isFalse);

        async.elapse(const Duration(seconds: 1));
        expect(transport.openCount, 2);
        client.close();
      });
    });

    test('a failed write drops the socket and schedules a reconnect', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        transport.last.emitJson(_joinAccepted);
        async.flushMicrotasks();
        expect(client.isConnected, isTrue);

        transport.last.failWrites = true;
        client.publish(const {'message': 'lost'});
        async.flushMicrotasks();

        expect(client.isConnected, isFalse);
        expect(transport.last.sinkClosed, isTrue);
        async.elapse(const Duration(seconds: 1));
        expect(transport.openCount, 2);
        client.close();
      });
    });

    test('a factory that throws is treated as a dropped connection', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport()
          ..connectError = StateError('handshake refused');
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        async.flushMicrotasks();
        expect(transport.requestedUris, hasLength(1));
        expect(transport.openCount, 0);

        async.elapse(const Duration(seconds: 1));
        expect(transport.openCount, 1, reason: 'the retry succeeds');
        client.close();
      });
    });

    test(
      'close() resets the backoff exponent for the next session',
      () {
        fakeAsync((async) {
          final transport = FakeWebSocketTransport();
          final client = SupabaseTelemetryRealtimeClient(
            channelFactory: transport.connect,
          );

          client.connect(config: _config, accessToken: 'jwt', userId: _userId);
          for (final seconds in const <int>[1, 2, 4]) {
            transport.last.emitError();
            async.flushMicrotasks();
            async.elapse(Duration(seconds: seconds));
          }
          expect(transport.openCount, 4);

          client.close();
          client.connect(config: _config, accessToken: 'jwt', userId: _userId);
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
          'known defect (DEFECT-1): close() clears _closed and _pending but '
          'never _reconnectAttempt, so the next session inherits the old '
          'exponent. Fix: reset _reconnectAttempt = 0 in close().',
    );

    test('current: close() leaves the previous backoff exponent armed', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        for (final seconds in const <int>[1, 2, 4]) {
          transport.last.emitError();
          async.flushMicrotasks();
          async.elapse(Duration(seconds: seconds));
        }
        expect(transport.openCount, 4);

        client.close();
        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        async.flushMicrotasks();
        expect(transport.openCount, 5);

        transport.last.emitError();
        async.flushMicrotasks();

        // TODO(DEFECT-1): the next line pins the defect. `_reconnectAttempt`
        // survives close(), so this brand new session waits 2^3 = 8s instead
        // of the 1s floor. When close() resets it, flip these two assertions
        // to `6` at one second and delete the eight second wait.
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
          final client = SupabaseTelemetryRealtimeClient(
            channelFactory: transport.connect,
          );

          client.connect(config: _config, accessToken: 'jwt', userId: _userId);
          final channel = transport.last;

          // One real transport failure, surfaced by both consumers the client
          // attaches: `stream.listen(onError:)` and `channel.ready`.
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
          'known defect (DEFECT-2): both onError paths call '
          '_handleDisconnect(), which is not idempotent — it advances '
          '_reconnectAttempt and re-arms the timer each time. Fix: guard '
          '_handleDisconnect() on the channel epoch that reported the failure.',
    );

    test('current: a failure on both error paths doubles the backoff step', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        final channel = transport.last;
        channel.emitError();
        async.flushMicrotasks();
        channel.failReady();
        async.flushMicrotasks();

        // TODO(DEFECT-2): the second _handleDisconnect() cancels the armed 1s
        // timer and re-arms at 2^1 = 2s. Once _handleDisconnect() is made
        // idempotent per channel epoch, expect 2 sockets at one second.
        async.elapse(const Duration(seconds: 1));
        expect(transport.openCount, 1, reason: 'defect: the 1s retry was lost');
        async.elapse(const Duration(seconds: 1));
        expect(transport.openCount, 2, reason: 'defect: retried at 2s');
        client.close();
      });
    });

    test(
      'publish() while disconnected does not bypass the scheduled reconnect',
      () {
        fakeAsync((async) {
          final transport = FakeWebSocketTransport();
          final client = SupabaseTelemetryRealtimeClient(
            channelFactory: transport.connect,
          );

          client.connect(config: _config, accessToken: 'jwt', userId: _userId);
          transport.last.emitError();
          async.flushMicrotasks();

          // A burst of telemetry during the backoff window must not become a
          // reconnect storm against an endpoint that just failed.
          for (var i = 0; i < 10; i++) {
            client.publish({'index': i});
          }
          async.flushMicrotasks();
          expect(
            transport.openCount,
            1,
            reason: 'publish() must respect the armed backoff timer',
          );

          async.elapse(const Duration(seconds: 1));
          expect(
            transport.openCount,
            2,
            reason: 'the scheduled retry still runs',
          );
          transport.last.emitJson(_joinAccepted);
          async.flushMicrotasks();
          expect(
            transport.last.decodedFrames,
            hasLength(11),
            reason: 'join + the 10 buffered rows',
          );
          client.close();
        });
      },
      skip:
          'known defect (DEFECT-5): publish() calls _open() whenever _channel '
          'is null, and _open() cancels _reconnectTimer — so every publish '
          'during an outage reconnects immediately. Fix: let publish() only '
          'enqueue while a reconnect is already scheduled.',
    );

    test('current: publish() while disconnected reconnects immediately', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        transport.last.emitError();
        async.flushMicrotasks();
        expect(transport.openCount, 1);

        client.publish(const {'message': 'during outage'});
        async.flushMicrotasks();

        // TODO(DEFECT-5): publish() -> _open() cancels the armed reconnect and
        // dials straight away, so the backoff never applies. When publish()
        // stops calling _open() while a retry is armed, this becomes 1 here
        // and 2 after the one second wait below.
        expect(transport.openCount, 2, reason: 'defect: backoff was bypassed');
        async.elapse(const Duration(seconds: 5));
        expect(
          transport.openCount,
          2,
          reason: 'defect: the armed retry timer was cancelled by _open()',
        );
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
          final client = SupabaseTelemetryRealtimeClient(
            channelFactory: transport.connect,
          );

          // Socket A opens and its `ready` handshake is still pending.
          client.connect(
            config: _config,
            accessToken: 'jwt-1',
            userId: _userId,
          );
          final orphan = transport.last;
          expect(orphan.readyCompleted, isFalse);

          // A token rotation supersedes it with socket B, which joins.
          client.connect(
            config: _config,
            accessToken: 'jwt-2',
            userId: _userId,
          );
          async.flushMicrotasks();
          expect(transport.openCount, 2);
          final live = transport.last;
          live.emitJson(_joinAccepted);
          async.flushMicrotasks();
          expect(client.isConnected, isTrue);

          // A's orphaned handshake finally fails. It belongs to a dead epoch.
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
          'channel.ready.then(onError: _handleDisconnect) with no epoch check, '
          'and _closeChannel() cannot detach it. Fix: capture the channel in '
          'the callback and ignore the result unless identical(_channel, '
          'channel) — the Rust client already does this on the success path.',
    );

    test('current: a superseded ready failure tears down the live socket', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt-1', userId: _userId);
        final orphan = transport.last;
        client.connect(config: _config, accessToken: 'jwt-2', userId: _userId);
        async.flushMicrotasks();
        final live = transport.last;
        live.emitJson(_joinAccepted);
        async.flushMicrotasks();
        expect(client.isConnected, isTrue);

        orphan.failReady();
        async.flushMicrotasks();

        // TODO(DEFECT-4): channel A's orphaned `ready` error runs
        // _handleDisconnect() against whatever channel is current, killing the
        // healthy socket B and starting a needless reconnect cycle.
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
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        transport.last.emitJson(_joinAccepted);
        async.flushMicrotasks();
        final channel = transport.last;
        expect(channel.hasListener, isTrue);
        expect(async.periodicTimerCount, 1, reason: 'the heartbeat is armed');

        client.close();
        async.flushMicrotasks();

        expect(channel.sinkClosed, isTrue);
        expect(
          channel.sink.lastCloseCode,
          isNull,
          reason: 'the client closes without a WebSocket status code',
        );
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
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        transport.last.emitError();
        async.flushMicrotasks();
        expect(async.nonPeriodicTimerCount, 1, reason: 'a retry is armed');

        client.close();
        expect(async.nonPeriodicTimerCount, 0);
        async.elapse(const Duration(minutes: 5));
        expect(transport.openCount, 1);
      });
    });
  });
}
