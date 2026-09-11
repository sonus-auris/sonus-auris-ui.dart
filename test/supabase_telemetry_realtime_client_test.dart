// Behavioural coverage for the generation-scoped Supabase telemetry socket.
// The pure reducer owns reconnect and authentication intent; these tests cover
// its WebSocket/timer interpreter and bounded immutable replay queue.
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

void _acceptJoin(FakeWebSocketChannel channel) {
  final reference = channel.decodedFrames.firstWhere(
    (frame) => frame['event'] == 'phx_join',
  )['ref'];
  channel.emitJson({..._joinAccepted, 'ref': reference});
}

/// Unwraps `broadcast` -> `payload` -> `entry` from a written frame.
Map<String, dynamic> _broadcastEntry(Map<String, dynamic> frame) {
  final envelope = frame['payload'] as Map<String, dynamic>;
  final broadcast = envelope['payload'] as Map<String, dynamic>;
  return broadcast['entry'] as Map<String, dynamic>;
}

void main() {
  test('bounded queue is immutable and keeps only newest values', () {
    final queued = boundedTelemetryQueue(
      current: const [
        {'index': 1},
        {'index': 2},
      ],
      next: const {'index': 3},
      limit: 2,
    );

    expect(queued.map((row) => row['index']), [2, 3]);
    expect(() => queued.add(const {'index': 4}), throwsUnsupportedError);
    expect(() => queued.last['index'] = 4, throwsUnsupportedError);
  });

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
        _acceptJoin(transport.last);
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

    test('an unanswered join times out and enters bounded backoff', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        client.connect(config: _config, accessToken: 'jwt', userId: _userId);
        final first = transport.last;
        async.elapse(const Duration(seconds: 9));
        expect(first.sinkClosed, isFalse);
        expect(transport.openCount, 1);

        async.elapse(const Duration(seconds: 1));
        expect(first.sinkClosed, isTrue);
        expect(client.isConnected, isFalse);
        expect(transport.openCount, 1, reason: 'retry still honors backoff');

        async.elapse(const Duration(seconds: 1));
        expect(transport.openCount, 2);
        client.close();
      });
    });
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

        _acceptJoin(transport.last);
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
        _acceptJoin(transport.last);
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
        _acceptJoin(transport.last);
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
        _acceptJoin(transport.last);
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
        _acceptJoin(transport.last);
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
        _acceptJoin(transport.last);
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
        _acceptJoin(transport.last);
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
        _acceptJoin(transport.last);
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

    test('close() resets the backoff exponent for the next session', () {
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
    );

    test('publish() while disconnected respects the scheduled reconnect', () {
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
        _acceptJoin(transport.last);
        async.flushMicrotasks();
        expect(
          transport.last.decodedFrames,
          hasLength(11),
          reason: 'join + the 10 buffered rows',
        );
        client.close();
      });
    });
  });

  group('epoch safety', () {
    test('a superseded ready future never tears down the live socket', () {
      fakeAsync((async) {
        final transport = FakeWebSocketTransport();
        final client = SupabaseTelemetryRealtimeClient(
          channelFactory: transport.connect,
        );

        // Socket A opens and its `ready` handshake is still pending.
        client.connect(config: _config, accessToken: 'jwt-1', userId: _userId);
        final orphan = transport.last;
        expect(orphan.readyCompleted, isFalse);

        // A token rotation supersedes it with socket B, which joins.
        client.connect(config: _config, accessToken: 'jwt-2', userId: _userId);
        async.flushMicrotasks();
        expect(transport.openCount, 2);
        final live = transport.last;
        _acceptJoin(live);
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
        _acceptJoin(transport.last);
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
