// Behaviour of the span lifecycle: nesting, batching, backpressure, shutdown.
//
// Everything here is deterministic. The recorder takes an injected clock and an
// injected Random, so no test in this file depends on wall-clock time or on
// real entropy, and none of them can flake.
import 'dart:async';
import 'dart:math';

import 'package:audio_dashcam/src/models/client_telemetry_span.dart';
import 'package:audio_dashcam/src/services/telemetry_span_recorder.dart';
import 'package:flutter_test/flutter_test.dart';

const String _traceId = '4bf92f3577b34da6a3ce929d0e0e4736';

class _Clock {
  DateTime _now = DateTime.utc(2026, 8, 23, 12);
  DateTime call() => _now;
  void advance(Duration by) => _now = _now.add(by);
}

class _Sink {
  final List<ClientTelemetrySpan> received = <ClientTelemetrySpan>[];
  int failures = 0;

  Future<void> call(List<ClientTelemetrySpan> spans) async {
    if (failures > 0) {
      failures -= 1;
      throw StateError('sink unavailable');
    }
    received.addAll(spans);
  }

  ClientTelemetrySpan named(String name) =>
      received.firstWhere((span) => span.name == name);
}

TelemetrySpanRecorder _recorder({
  required _Sink sink,
  required _Clock clock,
  int batchSize = 1,
  int maxQueueSize = 200,
  List<String>? diagnostics,
}) {
  return TelemetrySpanRecorder(
    sendSpans: sink.call,
    traceId: _traceId,
    batchSize: batchSize,
    maxQueueSize: maxQueueSize,
    clock: clock.call,
    random: Random(20260823),
    onDiagnostic: diagnostics == null ? null : diagnostics.add,
  );
}

void main() {
  group('TelemetrySpanRecorder', () {
    test('records a duration derived from the injected clock', () async {
      final sink = _Sink();
      final clock = _Clock();
      final recorder = _recorder(sink: sink, clock: clock);

      final span = recorder.start('segment.upload');
      clock.advance(const Duration(milliseconds: 1500));
      span.end();
      await recorder.flush();

      expect(sink.received, hasLength(1));
      expect(sink.named('segment.upload').durationMillis, 1500);
      expect(sink.named('segment.upload').status, TelemetrySpanStatus.ok);
    });

    test('nests spans under whatever is currently open', () async {
      final sink = _Sink();
      final recorder = _recorder(sink: sink, clock: _Clock());

      final parent = recorder.start('segment.upload');
      final child = recorder.start('segment.upload.put');
      expect(recorder.activeSpan, same(child));

      child.end();
      // Closing the child must restore the parent as the active span, or every
      // subsequent span is misparented.
      expect(recorder.activeSpan, same(parent));
      parent.end();
      await recorder.flush();

      expect(sink.named('segment.upload.put').parentSpanId, parent.spanId);
      expect(sink.named('segment.upload').parentSpanId, isNull);
    });

    test('ending twice is a no-op, so a finally block is safe', () async {
      final sink = _Sink();
      final recorder = _recorder(sink: sink, clock: _Clock());

      final span = recorder.start('segment.upload');
      span.end();
      span.end(status: TelemetrySpanStatus.error, message: 'should not apply');
      await recorder.flush();

      expect(sink.received, hasLength(1));
      expect(sink.received.single.status, TelemetrySpanStatus.ok);
    });

    test('trace() closes the span on the error path and rethrows', () async {
      final sink = _Sink();
      final recorder = _recorder(sink: sink, clock: _Clock());

      await expectLater(
        recorder.trace<void>('segment.upload', (_) async {
          throw const FormatException('bad segment');
        }),
        throwsA(isA<FormatException>()),
      );
      await recorder.flush();

      final span = sink.named('segment.upload');
      expect(span.status, TelemetrySpanStatus.error);
      // The type, never the message: an exception's toString routinely carries
      // a path, a URL with a token in it, or a fragment of the data.
      expect(span.statusMessage, 'FormatException');
      expect(span.statusMessage, isNot(contains('bad segment')));
      expect(recorder.activeSpan, isNull);
    });

    test('drops a malformed span instead of failing its whole batch', () async {
      final sink = _Sink();
      final diagnostics = <String>[];
      final recorder = TelemetrySpanRecorder(
        sendSpans: sink.call,
        traceId: 'not-a-valid-trace-id',
        batchSize: 1,
        clock: _Clock().call,
        random: Random(1),
        onDiagnostic: diagnostics.add,
      );

      recorder.start('segment.upload').end();
      await recorder.flush();

      expect(sink.received, isEmpty);
      expect(diagnostics.single, contains('Dropped malformed span'));
    });

    test('bounds the queue by dropping the oldest span', () async {
      final sink = _Sink();
      final diagnostics = <String>[];
      final recorder = _recorder(
        sink: sink,
        clock: _Clock(),
        batchSize: 1000, // never auto-flush during this test
        maxQueueSize: 2,
        diagnostics: diagnostics,
      );

      for (final name in <String>['first', 'second', 'third']) {
        recorder.start(name, nest: false).end();
      }
      expect(recorder.pendingCount, 2);
      await recorder.flush();

      // A device offline for a week must not grow this queue without bound, and
      // the newest spans are the ones a user reporting a problem now cares about.
      expect(sink.received.map((span) => span.name), <String>['second', 'third']);
      expect(diagnostics.where((line) => line.contains('queue full')), hasLength(1));
    });

    test('requeues a failed batch rather than losing it', () async {
      final sink = _Sink()..failures = 1;
      final diagnostics = <String>[];
      final recorder = _recorder(
        sink: sink,
        clock: _Clock(),
        batchSize: 1000,
        diagnostics: diagnostics,
      );

      recorder.start('segment.upload', nest: false).end();
      await recorder.flush();
      expect(sink.received, isEmpty);
      expect(recorder.pendingCount, 1);
      expect(diagnostics.single, contains('Span delivery failed'));

      await recorder.flush();
      expect(sink.received, hasLength(1));
      expect(recorder.pendingCount, 0);
    });

    test('closes spans still open at shutdown', () async {
      final sink = _Sink();
      final recorder = _recorder(sink: sink, clock: _Clock(), batchSize: 1000);

      recorder.start('segment.upload');
      await recorder.close();

      // Visible as an abandoned span rather than as one that never arrived.
      final span = sink.named('segment.upload');
      expect(span.isOpen, isFalse);
      expect(span.status, TelemetrySpanStatus.unset);
      expect(span.statusMessage, 'closed at shutdown');
    });

    test('generates span ids that satisfy the wire contract', () {
      final recorder = _recorder(sink: _Sink(), clock: _Clock(), batchSize: 1000);
      final ids = <String>{};
      for (var i = 0; i < 500; i++) {
        final span = recorder.start('probe', nest: false);
        expect(ClientTelemetrySpan.isValidSpanId(span.spanId), isTrue,
            reason: '${span.spanId} is not a valid span id');
        ids.add(span.spanId);
      }
      expect(ids, hasLength(500), reason: 'span ids collided');
    });

    test('records a state-machine transition as a content-free span', () async {
      final sink = _Sink();
      final recorder = _recorder(sink: sink, clock: _Clock());

      recorder.recordTransition(
        machine: 'segment_upload',
        action: 'succeed',
        before: <String, Object?>{
          'status': 'uploading',
          'activeGeneration': 2,
          'acknowledgedGeneration': 0,
        },
        after: <String, Object?>{
          'status': 'uploaded',
          'activeGeneration': 0,
          'acknowledgedGeneration': 2,
        },
      );
      await recorder.flush();

      final span = sink.named('segment_upload.succeed');
      expect(span.durationMillis, 0);
      expect(span.attributes['before.status'], 'uploading');
      expect(span.attributes['after.status'], 'uploaded');
      // The diff, so the console does not have to compute it for every row.
      expect(
        span.attributes['changed'],
        <String>['acknowledgedGeneration', 'activeGeneration', 'status'],
      );
    });

    test('a transition span carries no key, path or free text', () async {
      final sink = _Sink();
      final recorder = _recorder(sink: sink, clock: _Clock());

      // The projection SegmentUploadStateMachine.project() exposes, verbatim.
      // formal/upload_generation_model.py asserts that surface never grows, so
      // this call site cannot start leaking because a field was added there.
      recorder.recordTransition(
        machine: 'segment_upload',
        action: 'begin',
        before: <String, Object?>{'status': 'pending', 'isLocal': true},
        after: <String, Object?>{'status': 'uploading', 'isLocal': true},
      );
      await recorder.flush();

      final serialised = sink.received.single.toJson().toString();
      for (final forbidden in <String>['/', 'remoteKey', '@', 'Bearer']) {
        expect(serialised, isNot(contains(forbidden)),
            reason: 'transition spans must stay content-free');
      }
    });
  });
}
