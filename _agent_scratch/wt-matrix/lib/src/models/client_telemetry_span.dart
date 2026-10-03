// Model for one client-emitted OpenTelemetry span.
//
// The wire shape is fixed by two things that must agree:
//
//   * `supabase/migrations/20260823120000_client_telemetry_tracing.sql`, whose
//     CHECK constraints and `client_telemetry_span_guard` trigger reject
//     anything malformed; and
//   * `formal/contracts/client_span.v1.json`, the shared conformance vectors
//     that `formal/check_client_span_contract.py` replays through a real
//     PostgreSQL and `test/client_telemetry_span_test.dart` replays through
//     this class.
//
// Changing a bound here without changing both of those is the failure mode this
// arrangement exists to prevent.
import 'dart:convert';

/// OpenTelemetry span kind, restricted to the values the database accepts.
enum TelemetrySpanKind { internal, client, server, producer, consumer }

/// OpenTelemetry span status.
enum TelemetrySpanStatus { unset, ok, error }

class ClientTelemetrySpan {
  ClientTelemetrySpan({
    required this.traceId,
    required this.spanId,
    required this.name,
    required this.startedAtUtc,
    this.parentSpanId,
    this.kind = TelemetrySpanKind.internal,
    this.endedAtUtc,
    this.status = TelemetrySpanStatus.unset,
    this.statusMessage,
    Map<String, Object?> attributes = const <String, Object?>{},
  }) : attributes = Map<String, Object?>.unmodifiable(attributes);

  /// 32 lower-case hex characters, not all zero.
  final String traceId;

  /// 16 lower-case hex characters, not all zero.
  final String spanId;

  /// 16 lower-case hex characters, not all zero, and never equal to [spanId].
  final String? parentSpanId;

  final String name;
  final TelemetrySpanKind kind;
  final DateTime startedAtUtc;
  final DateTime? endedAtUtc;
  final TelemetrySpanStatus status;
  final String? statusMessage;
  final Map<String, Object?> attributes;

  bool get isOpen => endedAtUtc == null;

  /// Null while the span is open. The database recomputes this from the
  /// timestamps rather than trusting it, so a skewed client clock cannot poison
  /// latency aggregates; it is sent for the console's benefit only.
  int? get durationMillis {
    final ended = endedAtUtc;
    if (ended == null) {
      return null;
    }
    final millis = ended.difference(startedAtUtc).inMilliseconds;
    return millis < 0 ? 0 : millis;
  }

  static final RegExp _traceIdPattern = RegExp(r'^[0-9a-f]{32}$');
  static final RegExp _spanIdPattern = RegExp(r'^[0-9a-f]{16}$');

  static bool isValidTraceId(String? value) =>
      value != null &&
      _traceIdPattern.hasMatch(value) &&
      value != '0' * 32;

  static bool isValidSpanId(String? value) =>
      value != null && _spanIdPattern.hasMatch(value) && value != '0' * 16;

  /// Every reason this span would be rejected by the database, or empty.
  ///
  /// Returned as a list rather than a bool so the caller can log *which* bound
  /// was broken. A span that fails this is dropped client-side: sending it
  /// would take the whole batch down with it, and one malformed span must not
  /// cost the batch it travelled in.
  List<String> validate() {
    final problems = <String>[];
    if (!isValidTraceId(traceId)) {
      problems.add('traceId must be 32 lower-case hex characters and not all zero');
    }
    if (!isValidSpanId(spanId)) {
      problems.add('spanId must be 16 lower-case hex characters and not all zero');
    }
    if (parentSpanId != null && !isValidSpanId(parentSpanId)) {
      problems.add('parentSpanId must be 16 lower-case hex characters and not all zero');
    }
    if (parentSpanId != null && parentSpanId == spanId) {
      problems.add('a span cannot be its own parent');
    }
    final trimmed = name.trim();
    if (trimmed.isEmpty || trimmed.length > 160) {
      problems.add('name must be between 1 and 160 characters');
    }
    final ended = endedAtUtc;
    if (ended != null && ended.isBefore(startedAtUtc)) {
      problems.add('endedAtUtc must not precede startedAtUtc');
    }
    if (statusMessage != null && statusMessage!.length > 1024) {
      problems.add('statusMessage must be at most 1024 characters');
    }
    if (attributes.length > 64) {
      problems.add('a span may carry at most 64 attributes');
    }
    if (jsonEncode(attributes).length > 16384) {
      problems.add('attributes must serialise to at most 16 KiB');
    }
    return problems;
  }

  Map<String, Object?> toJson() {
    return <String, Object?>{
      'trace_id': traceId,
      'span_id': spanId,
      if (parentSpanId != null) 'parent_span_id': parentSpanId,
      'name': name.trim(),
      'kind': kind.name,
      'started_at': startedAtUtc.toUtc().toIso8601String(),
      if (endedAtUtc != null) 'ended_at': endedAtUtc!.toUtc().toIso8601String(),
      if (durationMillis != null) 'duration_ms': durationMillis,
      'status': status.name,
      if (statusMessage != null && statusMessage!.isNotEmpty)
        'status_message': statusMessage,
      'attributes': attributes,
    };
  }

  ClientTelemetrySpan copyWith({
    DateTime? endedAtUtc,
    TelemetrySpanStatus? status,
    String? statusMessage,
    Map<String, Object?>? attributes,
  }) {
    return ClientTelemetrySpan(
      traceId: traceId,
      spanId: spanId,
      parentSpanId: parentSpanId,
      name: name,
      kind: kind,
      startedAtUtc: startedAtUtc,
      endedAtUtc: endedAtUtc ?? this.endedAtUtc,
      status: status ?? this.status,
      statusMessage: statusMessage ?? this.statusMessage,
      attributes: attributes ?? this.attributes,
    );
  }

  @override
  String toString() => 'ClientTelemetrySpan($name, $traceId/$spanId)';
}
