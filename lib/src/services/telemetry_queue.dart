import 'dart:collection';
import 'dart:convert';

/// Canonical cross-language record contract owned by `ores-otel/ores.otel.log`.
const nextLoggersSchema = 'next-loggers/v1';

/// The only Sonus Auris events that may enter the mobile/web telemetry queue.
///
/// The closed enum is intentional: callers cannot pass arbitrary user text,
/// audio-derived text, file names, paths, request bodies, or error messages.
enum TelemetryEvent {
  applicationStarted,
  authenticationStateChanged,
  recordingStateChanged,
  uploadStateChanged,
}

extension TelemetryEventWireName on TelemetryEvent {
  String get wireName => switch (this) {
    TelemetryEvent.applicationStarted => 'sonus_auris_application_started',
    TelemetryEvent.authenticationStateChanged =>
      'sonus_auris_authentication_state_changed',
    TelemetryEvent.recordingStateChanged =>
      'sonus_auris_recording_state_changed',
    TelemetryEvent.uploadStateChanged => 'sonus_auris_upload_state_changed',
  };
}

enum TelemetryLevel { info, warn }

enum TelemetrySurface { mobile, web, desktop }

enum TelemetryPlatform { android, ios, web, macos, windows, linux, unknown }

enum ReleaseChannel { development, test, production }

enum TelemetryOutcome { started, succeeded, failed, denied, unavailable }

enum QueueDepthBucket { empty, low, medium, high }

enum EnqueueResult { enqueued, oversized }

enum FlushResult { sent, empty, busy, failed }

extension _EnumWireName on Enum {
  String get wireName => name;
}

/// Strict allowlist of low-cardinality, privacy-safe attributes.
///
/// Do not add identifiers, free-form strings, numeric audio measurements,
/// locations, filenames, URLs, headers, request/response bodies, or user input.
class SafeTelemetryAttributes {
  const SafeTelemetryAttributes({
    required this.surface,
    required this.platform,
    required this.releaseChannel,
    required this.authenticated,
    required this.outcome,
    required this.queueDepth,
  });

  final TelemetrySurface surface;
  final TelemetryPlatform platform;
  final ReleaseChannel releaseChannel;
  final bool authenticated;
  final TelemetryOutcome outcome;
  final QueueDepthBucket queueDepth;

  Map<String, Object> toJson() => <String, Object>{
    'component': 'flutter_client',
    'surface': surface.wireName,
    'platform': platform.wireName,
    'releaseChannel': releaseChannel.wireName,
    'authenticated': authenticated,
    'outcome': outcome.wireName,
    'queueDepth': queueDepth.wireName,
  };
}

/// A privacy-safe input record that can be converted to `next-loggers/v1`.
class SafeTelemetryRecord {
  const SafeTelemetryRecord({
    required this.event,
    required this.level,
    required this.attributes,
    required this.timestamp,
  });

  final TelemetryEvent event;
  final TelemetryLevel level;
  final SafeTelemetryAttributes attributes;
  final DateTime timestamp;

  Map<String, Object?> toNextLoggersJson(String localId) => <String, Object?>{
    'schema': nextLoggersSchema,
    'id': localId,
    'timestamp': timestamp.toUtc().toIso8601String(),
    'level': level.wireName.toUpperCase(),
    'runtime': 'flutter',
    'appName': 'sonus-auris',
    'message': event.wireName,
    'values': const <Object?>[],
    'fields': attributes.toJson(),
    'users': const <Object?>[],
    'traceIds': const <Object?>[],
    'tags': const <Object?>[],
    'context': const <Object?>[],
    'meta': const <Object?>[],
    'errors': const <Object?>[],
    'stackTrace': const <Object?>[],
  };
}

typedef TelemetryBatchSender =
    Future<void> Function(List<Map<String, Object?>> records);

class _QueuedRecord {
  const _QueuedRecord({required this.wireRecord, required this.serializedBytes});

  final Map<String, Object?> wireRecord;
  final int serializedBytes;
}

/// In-memory, bounded, single-flight queue for privacy-safe telemetry records.
///
/// This class owns no Supabase URL, publishable key, access token, HTTP client,
/// WebSocket, or OpenTelemetry provider. The signed-in application injects a
/// sender at flush time. Failed sends retain only the already-redacted records;
/// exception text and response bodies are never stored.
class BoundedTelemetryQueue {
  BoundedTelemetryQueue({
    this.maxRecords = 128,
    this.maxSerializedBytes = 64 * 1024,
  }) {
    if (maxRecords <= 0) {
      throw ArgumentError.value(maxRecords, 'maxRecords', 'must be positive');
    }
    if (maxSerializedBytes <= 0) {
      throw ArgumentError.value(
        maxSerializedBytes,
        'maxSerializedBytes',
        'must be positive',
      );
    }
  }

  final int maxRecords;
  final int maxSerializedBytes;
  final ListQueue<_QueuedRecord> _records = ListQueue<_QueuedRecord>();

  int _serializedBytes = 0;
  int _nextLocalId = 1;
  int _droppedRecords = 0;
  bool _flushing = false;

  int get length => _records.length;
  int get serializedBytes => _serializedBytes;
  int get droppedRecords => _droppedRecords;
  bool get isFlushing => _flushing;

  EnqueueResult enqueue(SafeTelemetryRecord record) {
    final wireRecord = record.toNextLoggersJson(
      'sonus-auris-local-${_nextLocalId++}',
    );
    final bytes = utf8.encode(jsonEncode(wireRecord)).length;

    if (bytes > maxSerializedBytes) {
      _droppedRecords += 1;
      return EnqueueResult.oversized;
    }

    while (_records.isNotEmpty &&
        (_records.length >= maxRecords ||
            _serializedBytes + bytes > maxSerializedBytes)) {
      _dropFirst();
    }

    _records.addLast(
      _QueuedRecord(wireRecord: wireRecord, serializedBytes: bytes),
    );
    _serializedBytes += bytes;
    return EnqueueResult.enqueued;
  }

  /// Sends at most [maxBatch] records through an authenticated app-owned
  /// boundary. Only one flush may run at a time.
  ///
  /// On failure, the original batch is restored to the front in its original
  /// order. Records enqueued while the send was in flight are dropped from the
  /// back first when needed to preserve both the retry batch and queue bounds.
  Future<FlushResult> flushOnce(
    TelemetryBatchSender sender, {
    int maxBatch = 20,
  }) async {
    if (maxBatch <= 0) {
      throw ArgumentError.value(maxBatch, 'maxBatch', 'must be positive');
    }
    if (_flushing) {
      return FlushResult.busy;
    }
    if (_records.isEmpty) {
      return FlushResult.empty;
    }

    _flushing = true;
    final batch = <_QueuedRecord>[];
    final count = maxBatch < _records.length ? maxBatch : _records.length;
    for (var index = 0; index < count; index += 1) {
      final queued = _records.removeFirst();
      _serializedBytes -= queued.serializedBytes;
      batch.add(queued);
    }

    try {
      final payload = List<Map<String, Object?>>.unmodifiable(
        batch.map(
          (queued) => Map<String, Object?>.unmodifiable(queued.wireRecord),
        ),
      );
      await sender(payload);
      return FlushResult.sent;
    } catch (_) {
      for (final queued in batch.reversed) {
        _restoreFirst(queued);
      }
      return FlushResult.failed;
    } finally {
      _flushing = false;
    }
  }

  void _restoreFirst(_QueuedRecord queued) {
    while (_records.isNotEmpty &&
        (_records.length >= maxRecords ||
            _serializedBytes + queued.serializedBytes > maxSerializedBytes)) {
      _dropLast();
    }

    if (_records.length >= maxRecords ||
        _serializedBytes + queued.serializedBytes > maxSerializedBytes) {
      _droppedRecords += 1;
      return;
    }

    _records.addFirst(queued);
    _serializedBytes += queued.serializedBytes;
  }

  void _dropFirst() {
    final dropped = _records.removeFirst();
    _serializedBytes -= dropped.serializedBytes;
    _droppedRecords += 1;
  }

  void _dropLast() {
    final dropped = _records.removeLast();
    _serializedBytes -= dropped.serializedBytes;
    _droppedRecords += 1;
  }
}
