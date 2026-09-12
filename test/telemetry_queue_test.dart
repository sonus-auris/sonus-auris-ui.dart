import 'dart:async';
import 'dart:convert';

import 'package:audio_dashcam/src/services/telemetry_queue.dart';
import 'package:flutter_test/flutter_test.dart';

SafeTelemetryRecord record(
  TelemetryEvent event, {
  TelemetryOutcome outcome = TelemetryOutcome.succeeded,
}) => SafeTelemetryRecord(
  event: event,
  level: outcome == TelemetryOutcome.failed
      ? TelemetryLevel.warn
      : TelemetryLevel.info,
  attributes: SafeTelemetryAttributes(
    surface: TelemetrySurface.mobile,
    platform: TelemetryPlatform.android,
    releaseChannel: ReleaseChannel.test,
    authenticated: true,
    outcome: outcome,
    queueDepth: QueueDepthBucket.low,
  ),
  timestamp: DateTime.utc(2026, 9, 1, 12, 30),
);

void main() {
  test('emits an exact low-cardinality next-loggers record', () async {
    final queue = BoundedTelemetryQueue();
    expect(
      queue.enqueue(record(TelemetryEvent.recordingStateChanged)),
      EnqueueResult.enqueued,
    );

    late List<Map<String, Object?>> payload;
    expect(
      await queue.flushOnce((records) async => payload = records),
      FlushResult.sent,
    );

    expect(payload, hasLength(1));
    final wire = payload.single;
    expect(wire.keys.toSet(), {
      'schema',
      'id',
      'timestamp',
      'level',
      'runtime',
      'appName',
      'message',
      'values',
      'fields',
      'users',
      'traceIds',
      'tags',
      'context',
      'meta',
      'errors',
      'stackTrace',
    });
    expect(wire['schema'], nextLoggersSchema);
    expect(wire['runtime'], 'flutter');
    expect(wire['appName'], 'sonus-auris');
    expect(wire['message'], 'sonus_auris_recording_state_changed');
    expect(wire['values'], isEmpty);
    expect(wire['users'], isEmpty);
    expect(wire['context'], isEmpty);
    expect(wire['meta'], isEmpty);
    expect(wire['errors'], isEmpty);
    expect(wire['stackTrace'], isEmpty);

    final fields = (wire['fields'] as Map).cast<String, Object?>();
    expect(fields.keys.toSet(), {
      'component',
      'surface',
      'platform',
      'releaseChannel',
      'authenticated',
      'outcome',
      'queueDepth',
    });
    expect(fields, {
      'component': 'flutter_client',
      'surface': 'mobile',
      'platform': 'android',
      'releaseChannel': 'test',
      'authenticated': true,
      'outcome': 'succeeded',
      'queueDepth': 'low',
    });
  });

  test('record cannot contain Sonus Auris private payload vocabulary', () async {
    final queue = BoundedTelemetryQueue();
    queue.enqueue(
      record(
        TelemetryEvent.uploadStateChanged,
        outcome: TelemetryOutcome.failed,
      ),
    );

    late String encoded;
    await queue.flushOnce((records) async {
      encoded = jsonEncode(records).toLowerCase();
    });

    for (final forbidden in <String>[
      'raw_audio_bytes',
      'spoken words from the recording',
      'person@example.com',
      'bearer user-access-token',
      'authorization-header-value',
      'session-cookie-value',
      'recording-key-material',
      'supabase-service-role-secret',
      '/users/person/private/clip.m4a',
      'https://private-storage.example/object',
      'raw request body',
      'raw response body',
    ]) {
      expect(encoded, isNot(contains(forbidden)));
    }
  });

  test('count pressure drops the oldest record', () async {
    final queue = BoundedTelemetryQueue(maxRecords: 2);
    queue.enqueue(record(TelemetryEvent.applicationStarted));
    queue.enqueue(record(TelemetryEvent.authenticationStateChanged));
    queue.enqueue(record(TelemetryEvent.uploadStateChanged));

    expect(queue.length, 2);
    expect(queue.droppedRecords, 1);

    late List<Map<String, Object?>> payload;
    await queue.flushOnce((records) async => payload = records);
    expect(
      payload.map((wire) => wire['message']),
      <Object?>[
        'sonus_auris_authentication_state_changed',
        'sonus_auris_upload_state_changed',
      ],
    );
  });

  test('serialized byte pressure remains bounded', () async {
    final sizingQueue = BoundedTelemetryQueue(maxSerializedBytes: 1024 * 1024);
    sizingQueue.enqueue(record(TelemetryEvent.applicationStarted));
    final oneRecordBytes = sizingQueue.serializedBytes;

    final queue = BoundedTelemetryQueue(
      maxRecords: 10,
      maxSerializedBytes: oneRecordBytes,
    );
    expect(
      queue.enqueue(record(TelemetryEvent.applicationStarted)),
      EnqueueResult.enqueued,
    );
    expect(
      queue.enqueue(record(TelemetryEvent.applicationStarted)),
      EnqueueResult.enqueued,
    );

    expect(queue.length, 1);
    expect(queue.serializedBytes, lessThanOrEqualTo(oneRecordBytes));
    expect(queue.droppedRecords, 1);
  });

  test('failed send restores the batch and stores no exception text', () async {
    final queue = BoundedTelemetryQueue(maxRecords: 2);
    queue.enqueue(record(TelemetryEvent.applicationStarted));
    queue.enqueue(record(TelemetryEvent.authenticationStateChanged));

    expect(
      await queue.flushOnce((_) async {
        throw StateError(
          'Bearer secret-token person@example.com raw response body',
        );
      }),
      FlushResult.failed,
    );
    expect(queue.length, 2);

    late String encoded;
    expect(
      await queue.flushOnce((records) async => encoded = jsonEncode(records)),
      FlushResult.sent,
    );
    expect(encoded, isNot(contains('secret-token')));
    expect(encoded, isNot(contains('person@example.com')));
    expect(encoded, isNot(contains('raw response body')));
  });

  test('failed in-flight batch wins over newly enqueued records', () async {
    final queue = BoundedTelemetryQueue(maxRecords: 2);
    queue.enqueue(record(TelemetryEvent.applicationStarted));
    queue.enqueue(record(TelemetryEvent.authenticationStateChanged));

    final entered = Completer<void>();
    final release = Completer<void>();
    final firstFlush = queue.flushOnce((_) async {
      entered.complete();
      await release.future;
      throw StateError('synthetic transport failure');
    });

    await entered.future;
    queue.enqueue(record(TelemetryEvent.recordingStateChanged));
    queue.enqueue(record(TelemetryEvent.uploadStateChanged));
    release.complete();

    expect(await firstFlush, FlushResult.failed);
    expect(queue.length, 2);
    expect(queue.droppedRecords, 2);

    late List<Map<String, Object?>> payload;
    await queue.flushOnce((records) async => payload = records);
    expect(
      payload.map((wire) => wire['message']),
      <Object?>[
        'sonus_auris_application_started',
        'sonus_auris_authentication_state_changed',
      ],
    );
  });

  test('flush is single-flight and honors the batch limit', () async {
    final queue = BoundedTelemetryQueue();
    queue.enqueue(record(TelemetryEvent.applicationStarted));
    queue.enqueue(record(TelemetryEvent.authenticationStateChanged));
    queue.enqueue(record(TelemetryEvent.uploadStateChanged));

    final entered = Completer<void>();
    final release = Completer<void>();
    final firstFlush = queue.flushOnce(
      (records) async {
        expect(records, hasLength(2));
        entered.complete();
        await release.future;
      },
      maxBatch: 2,
    );

    await entered.future;
    expect(queue.isFlushing, isTrue);
    expect(await queue.flushOnce((_) async {}), FlushResult.busy);
    release.complete();
    expect(await firstFlush, FlushResult.sent);
    expect(queue.length, 1);
    expect(await queue.flushOnce((_) async {}), FlushResult.sent);
    expect(await queue.flushOnce((_) async {}), FlushResult.empty);
  });
}
