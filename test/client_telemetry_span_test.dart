// Dart half of the shared client-span conformance contract.
//
// The vectors in `formal/contracts/client_span.v1.json` are replayed here
// through `ClientTelemetrySpan.validate()` and, by
// `formal/check_client_span_contract.py`, through a real PostgreSQL carrying
// `20260823120000_client_telemetry_tracing.sql`. Both sides must reach the same
// verdict on every vector.
//
// The asymmetry is the reason this test exists. Dart being stricter than the
// database only wastes a span. Dart being laxer is an outage: the REST outbox
// posts spans in batches, so a single span the database rejects fails the
// insert for every good span travelling with it.
import 'dart:convert';
import 'dart:io';

import 'package:audio_dashcam/src/models/client_telemetry_span.dart';
import 'package:flutter_test/flutter_test.dart';

/// Vectors whose rejection the Dart type system makes unrepresentable.
///
/// `kind` and `status` are enums, so an unknown value cannot be constructed at
/// all and there is nothing for `validate()` to reject. The database still
/// checks them, because a hand-written REST payload is not built through this
/// class.
const Set<String> _dartUnrepresentable = <String>{'unknown-kind'};

void main() {
  final contractFile = File('formal/contracts/client_span.v1.json');

  group('client span conformance contract', () {
    late List<Map<String, Object?>> vectors;

    setUpAll(() {
      expect(
        contractFile.existsSync(),
        isTrue,
        reason: 'formal/contracts/client_span.v1.json must be present; it is '
            'the shared source of truth for this test and for '
            'formal/check_client_span_contract.py',
      );
      final decoded =
          jsonDecode(contractFile.readAsStringSync()) as Map<String, Object?>;
      expect(decoded['contract'], 'sonus-auris/client-span/v1');
      vectors = (decoded['vectors'] as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(vectors, isNotEmpty);
    });

    test('every vector reaches the verdict the database reaches', () {
      final disagreements = <String>[];
      for (final vector in vectors) {
        final name = vector['name'] as String;
        if (_dartUnrepresentable.contains(name)) {
          continue;
        }
        final span = _spanFrom(vector['span'] as Map<String, Object?>);
        final problems = span.validate();
        final rejectedByDart = problems.isNotEmpty;
        final rejectedByDatabase = vector['expect'] == 'reject';

        if (rejectedByDart && !rejectedByDatabase) {
          disagreements.add(
            '$name: Dart rejects (${problems.join('; ')}) a span the database stores',
          );
        } else if (rejectedByDatabase && !rejectedByDart) {
          disagreements.add(
            '$name: Dart accepts a span the database rejects — this drops the whole batch',
          );
        }
      }
      expect(disagreements, isEmpty, reason: disagreements.join('\n'));
    });

    test('the vector set exercises acceptance, rejection and sanitisation', () {
      // A contract with no rejections proves nothing about the constraints.
      final outcomes = vectors.map((vector) => vector['expect']).toSet();
      expect(outcomes, containsAll(<String>['accept', 'reject', 'sanitize']));
    });
  });

  group('ClientTelemetrySpan', () {
    test('duration is derived from the timestamps', () {
      final started = DateTime.utc(2026, 8, 23, 12);
      final span = ClientTelemetrySpan(
        traceId: '4bf92f3577b34da6a3ce929d0e0e4736',
        spanId: '00f067aa0ba902b7',
        name: 'segment.upload',
        startedAtUtc: started,
        endedAtUtc: started.add(const Duration(milliseconds: 1500)),
      );
      expect(span.durationMillis, 1500);
      expect(span.isOpen, isFalse);
    });

    test('an open span has no duration', () {
      final span = ClientTelemetrySpan(
        traceId: '4bf92f3577b34da6a3ce929d0e0e4736',
        spanId: '00f067aa0ba902b7',
        name: 'segment.upload',
        startedAtUtc: DateTime.utc(2026, 8, 23, 12),
      );
      expect(span.isOpen, isTrue);
      expect(span.durationMillis, isNull);
      expect(span.toJson().containsKey('duration_ms'), isFalse);
    });

    test('validate names every broken bound rather than the first', () {
      final span = ClientTelemetrySpan(
        traceId: 'nope',
        spanId: 'also-nope',
        name: '',
        startedAtUtc: DateTime.utc(2026, 8, 23, 12),
      );
      // Three independent problems; a validator that short-circuits would make
      // the second fix reveal the third and turn one debugging session into
      // three.
      expect(span.validate().length, greaterThanOrEqualTo(3));
    });

    test('rejects the all-zero ids OpenTelemetry reserves', () {
      expect(ClientTelemetrySpan.isValidTraceId('0' * 32), isFalse);
      expect(ClientTelemetrySpan.isValidSpanId('0' * 16), isFalse);
      expect(
        ClientTelemetrySpan.isValidTraceId('4bf92f3577b34da6a3ce929d0e0e4736'),
        isTrue,
      );
    });

    test('rejects upper-case hex, which the wire format forbids', () {
      expect(
        ClientTelemetrySpan.isValidTraceId('4BF92F3577B34DA6A3CE929D0E0E4736'),
        isFalse,
      );
    });

    test('toJson omits absent optionals rather than sending nulls', () {
      final json = ClientTelemetrySpan(
        traceId: '4bf92f3577b34da6a3ce929d0e0e4736',
        spanId: '00f067aa0ba902b7',
        name: 'segment.upload',
        startedAtUtc: DateTime.utc(2026, 8, 23, 12),
      ).toJson();
      expect(json.containsKey('parent_span_id'), isFalse);
      expect(json.containsKey('ended_at'), isFalse);
      expect(json.containsKey('status_message'), isFalse);
      expect(json['status'], 'unset');
    });
  });
}

ClientTelemetrySpan _spanFrom(Map<String, Object?> json) {
  return ClientTelemetrySpan(
    traceId: json['trace_id'] as String? ?? '',
    spanId: json['span_id'] as String? ?? '',
    parentSpanId: json['parent_span_id'] as String?,
    name: json['name'] as String? ?? '',
    kind: TelemetrySpanKind.values.firstWhere(
      (value) => value.name == json['kind'],
      orElse: () => TelemetrySpanKind.internal,
    ),
    startedAtUtc: DateTime.parse(json['started_at'] as String).toUtc(),
    endedAtUtc: json['ended_at'] == null
        ? null
        : DateTime.parse(json['ended_at'] as String).toUtc(),
    status: TelemetrySpanStatus.values.firstWhere(
      (value) => value.name == json['status'],
      orElse: () => TelemetrySpanStatus.unset,
    ),
    statusMessage: json['status_message'] as String?,
    attributes: (json['attributes'] as Map<Object?, Object?>? ?? const {})
        .map((key, value) => MapEntry(key.toString(), value)),
  );
}
