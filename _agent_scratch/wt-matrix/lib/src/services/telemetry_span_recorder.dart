// Span lifecycle for the Sonus Auris clients.
//
// `OresTelemetryBridge` already turns diagnostics into `next-loggers/v1`
// records and carries a `traceId` and a `spanId` on each one. What it does not
// have is a *span*: the span id is minted fresh per log line, so nothing nests,
// nothing has a duration, and two records emitted inside the same operation are
// related only by their trace id. Every question of the form "how long did the
// upload take, and what was happening inside it" is unanswerable.
//
// This adds the missing lifecycle. A span is opened, optionally nested under
// whatever span is currently active, and closed with a status and a duration.
// Log records emitted while a span is active inherit its ids automatically, so
// the existing `client_telemetry` rows become navigable from the span they
// happened inside.
//
// Two things are deliberate:
//
//   * Spans are validated before they are queued. `ClientTelemetrySpan.validate`
//     mirrors the database's CHECK constraints, and a span that fails is
//     dropped with a diagnostic rather than posted. The outbox posts in
//     batches, so one malformed span would otherwise take every good span in
//     its batch down with it.
//   * The active-span stack is per-recorder, not global. Dart's zone-local
//     values would give ambient nesting across async gaps, but `ores` already
//     owns the ambient log context and two independent ambient stacks that can
//     disagree is worse than one explicit one.
import 'dart:async';
import 'dart:math';

import '../models/client_telemetry_span.dart';

typedef TelemetrySpanSink = FutureOr<void> Function(List<ClientTelemetrySpan> spans);
typedef TelemetrySpanDiagnostic = void Function(String message);

/// A span that has been started and not yet ended.
///
/// Handed to the caller so that `end` is the only way to close it. Ending twice
/// is a no-op rather than an error: a `finally` block that closes a span an
/// error path already closed is ordinary code, not a bug worth throwing over.
class TelemetrySpanHandle {
  TelemetrySpanHandle._(this._recorder, this._span);

  final TelemetrySpanRecorder _recorder;
  ClientTelemetrySpan _span;
  bool _ended = false;

  String get traceId => _span.traceId;
  String get spanId => _span.spanId;
  bool get isEnded => _ended;

  /// Attach attributes to an open span. Ignored once the span has ended.
  void setAttributes(Map<String, Object?> attributes) {
    if (_ended) {
      return;
    }
    _span = _span.copyWith(
      attributes: <String, Object?>{..._span.attributes, ...attributes},
    );
  }

  void end({
    TelemetrySpanStatus status = TelemetrySpanStatus.ok,
    String? message,
    Map<String, Object?> attributes = const <String, Object?>{},
  }) {
    if (_ended) {
      return;
    }
    _ended = true;
    _span = _span.copyWith(
      endedAtUtc: _recorder._now(),
      status: status,
      statusMessage: message,
      attributes: <String, Object?>{..._span.attributes, ...attributes},
    );
    _recorder._close(this, _span);
  }

  /// Close the span as an error, recording the exception type but not its
  /// message. An exception's `toString()` routinely contains a file path, a
  /// URL with a token in it, or a fragment of the data being processed.
  void endWithError(Object error, {Map<String, Object?> attributes = const <String, Object?>{}}) {
    end(
      status: TelemetrySpanStatus.error,
      message: error.runtimeType.toString(),
      attributes: attributes,
    );
  }
}

class TelemetrySpanRecorder {
  TelemetrySpanRecorder({
    required this.sendSpans,
    required String traceId,
    this.onDiagnostic,
    int batchSize = 20,
    Duration flushInterval = const Duration(milliseconds: 250),
    int maxQueueSize = 200,
    Random? random,
    DateTime Function()? clock,
  })  : _traceId = traceId,
        _batchSize = batchSize < 1 ? 1 : batchSize,
        _flushInterval = flushInterval,
        _maxQueueSize = maxQueueSize < 1 ? 1 : maxQueueSize,
        _random = random ?? Random.secure(),
        _clock = clock;

  final TelemetrySpanSink sendSpans;
  final TelemetrySpanDiagnostic? onDiagnostic;

  final String _traceId;
  final int _batchSize;
  final Duration _flushInterval;
  final int _maxQueueSize;
  final Random _random;
  final DateTime Function()? _clock;

  final List<ClientTelemetrySpan> _queue = <ClientTelemetrySpan>[];
  final List<TelemetrySpanHandle> _active = <TelemetrySpanHandle>[];
  Timer? _flushTimer;
  bool _closed = false;

  /// The innermost span currently open, if any. Log records emitted now should
  /// carry these ids.
  TelemetrySpanHandle? get activeSpan => _active.isEmpty ? null : _active.last;

  String get traceId => _traceId;

  /// How many spans are waiting to be delivered. Exposed for tests and for the
  /// diagnostics panel; a queue that only grows means the sink is failing.
  int get pendingCount => _queue.length;

  TelemetrySpanHandle start(
    String name, {
    TelemetrySpanKind kind = TelemetrySpanKind.internal,
    Map<String, Object?> attributes = const <String, Object?>{},
    TelemetrySpanHandle? parent,
    bool nest = true,
  }) {
    final effectiveParent = parent ?? (nest ? activeSpan : null);
    final span = ClientTelemetrySpan(
      traceId: _traceId,
      spanId: _newSpanId(),
      parentSpanId: effectiveParent?.spanId,
      name: name,
      kind: kind,
      startedAtUtc: _now(),
      attributes: attributes,
    );
    final handle = TelemetrySpanHandle._(this, span);
    if (nest) {
      _active.add(handle);
    }
    return handle;
  }

  /// Run [body] inside a span, closing it on both the success and error paths.
  ///
  /// This is the form worth preferring: a span opened by hand in a method with
  /// more than one `return` is a span that leaks.
  Future<T> trace<T>(
    String name,
    Future<T> Function(TelemetrySpanHandle span) body, {
    TelemetrySpanKind kind = TelemetrySpanKind.internal,
    Map<String, Object?> attributes = const <String, Object?>{},
  }) async {
    final span = start(name, kind: kind, attributes: attributes);
    try {
      final result = await body(span);
      span.end();
      return result;
    } catch (error) {
      span.endWithError(error);
      rethrow;
    }
  }

  /// Record a state-machine transition as a zero-duration span.
  ///
  /// The projection is the content-free one
  /// (`SegmentUploadStateMachine.project`), which is what makes this safe to
  /// send: it carries a status and three integers, never a path or a key. The
  /// exhaustive checker in `formal/upload_generation_model.py` asserts that
  /// projection surface never grows, so this call site cannot start leaking
  /// because someone added a field to the projection.
  void recordTransition({
    required String machine,
    required String action,
    required Map<String, Object?> before,
    required Map<String, Object?> after,
  }) {
    final now = _now();
    final span = ClientTelemetrySpan(
      traceId: _traceId,
      spanId: _newSpanId(),
      parentSpanId: activeSpan?.spanId,
      name: '$machine.$action',
      kind: TelemetrySpanKind.internal,
      startedAtUtc: now,
      endedAtUtc: now,
      status: TelemetrySpanStatus.ok,
      attributes: <String, Object?>{
        'machine': machine,
        'action': action,
        for (final entry in before.entries) 'before.${entry.key}': entry.value,
        for (final entry in after.entries) 'after.${entry.key}': entry.value,
        'changed': _changedKeys(before, after),
      },
    );
    _enqueue(span);
  }

  static List<String> _changedKeys(
    Map<String, Object?> before,
    Map<String, Object?> after,
  ) {
    final changed = <String>[];
    for (final key in <String>{...before.keys, ...after.keys}) {
      if (before[key] != after[key]) {
        changed.add(key);
      }
    }
    changed.sort();
    return changed;
  }

  void _close(TelemetrySpanHandle handle, ClientTelemetrySpan span) {
    // Pop this handle and anything still open above it. A child left open when
    // its parent closes is a bug in the caller, but dropping it silently would
    // leave the stack permanently wrong for every span after it.
    final index = _active.indexOf(handle);
    if (index >= 0) {
      final orphans = _active.length - index - 1;
      if (orphans > 0) {
        _diagnose('$orphans span(s) still open when ${span.name} closed');
      }
      _active.removeRange(index, _active.length);
    }
    _enqueue(span);
  }

  void _enqueue(ClientTelemetrySpan span) {
    if (_closed) {
      return;
    }
    final problems = span.validate();
    if (problems.isNotEmpty) {
      // Dropped rather than sent. See the class doc: the outbox posts batches.
      _diagnose('Dropped malformed span ${span.name}: ${problems.join('; ')}');
      return;
    }
    if (_queue.length >= _maxQueueSize) {
      // Drop the oldest. Telemetry must not grow without bound on a device that
      // has been offline for a week, and the newest spans are the ones a user
      // reporting a problem right now cares about.
      _queue.removeAt(0);
      _diagnose('Span queue full; dropped the oldest span');
    }
    _queue.add(span);
    if (_queue.length >= _batchSize) {
      unawaited(flush());
    } else {
      _flushTimer ??= Timer(_flushInterval, () {
        _flushTimer = null;
        unawaited(flush());
      });
    }
  }

  Future<void> flush() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_queue.isEmpty) {
      return;
    }
    final batch = List<ClientTelemetrySpan>.unmodifiable(_queue);
    _queue.clear();
    try {
      await sendSpans(batch);
    } catch (error) {
      // Put the batch back so a transient failure does not lose it, but only
      // up to the cap: an endpoint that is down for an hour must not turn this
      // queue into the reason the app runs out of memory.
      final restored = batch.take(_maxQueueSize - _queue.length).toList();
      _queue.insertAll(0, restored);
      _diagnose('Span delivery failed (${batch.length} queued): $error');
    }
  }

  Future<void> close() async {
    if (_closed) {
      return;
    }
    // Close any span still open, so a shutdown mid-operation is visible as an
    // abandoned span rather than as a span that simply never arrived.
    for (final handle in _active.reversed.toList()) {
      handle.end(status: TelemetrySpanStatus.unset, message: 'closed at shutdown');
    }
    _active.clear();
    await flush();
    _closed = true;
    _flushTimer?.cancel();
    _flushTimer = null;
  }

  void _diagnose(String message) {
    final sink = onDiagnostic;
    if (sink != null) {
      sink(message);
    }
  }

  DateTime _now() => (_clock?.call() ?? DateTime.now()).toUtc();

  /// 16 lower-case hex characters, never all zero.
  ///
  /// Generated from `Random.secure` rather than from a UUID substring: a UUID
  /// v4 has fixed version and variant nibbles, so slicing 16 characters out of
  /// one yields an id with materially less than 64 bits of entropy depending on
  /// where the slice lands.
  String _newSpanId() {
    while (true) {
      final buffer = StringBuffer();
      for (var i = 0; i < 16; i++) {
        buffer.write(_random.nextInt(16).toRadixString(16));
      }
      final candidate = buffer.toString();
      if (candidate != '0' * 16) {
        return candidate;
      }
    }
  }
}
