import 'package:audio_dashcam/src/services/acoustic/audio_search_artifact_batch.dart';
import 'package:audio_dashcam/src/services/acoustic/audio_search_indexer.dart';
import 'package:flutter_test/flutter_test.dart';

const recordingId = '20000000-0000-4000-8000-000000000001';
const eventId = '80000000-0000-4000-8000-000000000001';
const consentId = '40000000-0000-4000-8000-000000000001';

void main() {
  const config = FourierLandmarkConfig(
    sampleRateHz: 8000,
    fftSize: 256,
    hopSize: 64,
    minFrequencyHz: 100,
    maxFrequencyHz: 3000,
    peaksPerFrame: 5,
    peakNeighborhoodBins: 2,
    minimumPeakPowerRatio: 0.005,
    fanout: 6,
    minimumTargetDeltaFrames: 1,
    maximumTargetDeltaFrames: 12,
    maximumSamples: 20000,
    maximumFrames: 400,
    maximumLandmarks: 50000,
  );

  OnDeviceAudioSearchIndex index({String id = eventId}) {
    final createdAt = DateTime.utc(2026, 9, 8, 12);
    return OnDeviceAudioSearchIndex(
      recordingId: recordingId,
      indexGeneration: 'generation-2026-09-08',
      sourceRevision: 7,
      descriptions: <AudioDescriptionIndexDocument>[
        AudioDescriptionIndexDocument(
          eventId: id,
          recordingId: recordingId,
          overlapGroupId: '70000000-0000-4000-8000-000000000001',
          startOffsetMs: 100,
          endOffsetMs: 900,
          eventKind: 'machinery',
          languageTag: 'en',
          descriptorModel: 'sonus-caption-mobile',
          descriptorModelVersion: '1.0.0',
          confidence: 0.93,
          indexGeneration: 'generation-2026-09-08',
          sourceRevision: 7,
          retentionExpiresAt: createdAt.add(const Duration(days: 30)),
          description: 'Metallic rattle while the vehicle accelerates.',
          tags: const <String>['metallic', 'rattle'],
          entities: const <String>['vehicle'],
        ),
      ],
      landmarks: <AudioSearchLandmark>[
        AudioSearchLandmark(
          extractorRevision: config.extractorRevision,
          parameterDigest: config.parameterDigest,
          hashHex: '0123456789abcdef',
          anchorOffsetMs: 200,
          anchorFrequencyBin: 14,
          targetFrequencyBin: 33,
          deltaTimeMs: 128,
        ),
      ],
    );
  }

  test('local-only indexing never creates a cloud protocol message', () {
    final payload = const AudioSearchArtifactBatchBuilder(config).build(
      index: index(),
      uploadMode: AudioSearchUploadMode.localOnly,
      batchId: '30000000-0000-4000-8000-000000000001',
      durationMs: 2000,
      createdAt: DateTime.utc(2026, 9, 8, 12),
    );
    expect(payload, isNull);
  });

  test('derived-search batch is complete and owner-free', () {
    final payload = const AudioSearchArtifactBatchBuilder(config).build(
      index: index(),
      uploadMode: AudioSearchUploadMode.derivedSearch,
      batchId: '30000000-0000-4000-8000-000000000001',
      durationMs: 2000,
      createdAt: DateTime.utc(2026, 9, 8, 12),
      consentReceiptId: consentId,
    )!;

    expect(payload['message_type'], 'artifact_batch');
    expect(payload['protocol'], 'sonus.audio-search');
    expect(payload['protocol_version'], 1);
    expect(payload['recording_id'], recordingId);
    expect(payload['duration_ms'], 2000);
    expect(payload['upload_mode'], 'derived_search');
    expect(payload['index_generation'], 'generation-2026-09-08');
    expect(payload['source_revision'], 7);
    expect(payload['audio_objects'], isEmpty);
    expect(payload['embeddings'], isEmpty);
    expect(payload['tombstones'], isEmpty);
    expect(payload.containsKey('account_id'), isFalse);
    expect(payload.containsKey('user_id'), isFalse);
    expect(
      payload['idempotency_key'],
      matches(RegExp(r'^[0-9a-f]{64}$')),
    );

    final algorithm =
        (payload['fingerprint_algorithm']! as Map).cast<String, Object?>();
    expect(algorithm['version'], config.extractorRevision);
    expect(algorithm['parameters_sha256'], config.parameterDigest);
    expect(algorithm['window_size_samples'], config.fftSize);

    final event = ((payload['event_layers']! as List).single as Map)
        .cast<String, Object?>();
    expect(event['event_id'], eventId);
    expect(event['created_at'], '2026-09-08T12:00:00.000Z');
    expect(event['retention_expires_at'], '2026-10-08T12:00:00.000Z');
    expect(event.containsKey('search_terms'), isFalse);

    final landmark = ((payload['landmarks']! as List).single as Map)
        .cast<String, Object?>();
    expect(landmark['recording_id'], recordingId);
    expect(landmark['index_generation'], 'generation-2026-09-08');
    expect(landmark['source_revision'], 7);
    expect(landmark['fingerprint_version'], config.extractorRevision);
    expect(
      landmark['landmark_id'],
      matches(
        RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
        ),
      ),
    );
  });

  test('semantic idempotency excludes the retry operation id', () {
    final builder = const AudioSearchArtifactBatchBuilder(config);
    final first = builder.build(
      index: index(),
      uploadMode: AudioSearchUploadMode.derivedSearch,
      batchId: '30000000-0000-4000-8000-000000000001',
      durationMs: 2000,
      createdAt: DateTime.utc(2026, 9, 8, 12),
      consentReceiptId: consentId,
    )!;
    final retry = builder.build(
      index: index(),
      uploadMode: AudioSearchUploadMode.derivedSearch,
      batchId: '30000000-0000-4000-8000-000000000002',
      durationMs: 2000,
      createdAt: DateTime.utc(2026, 9, 8, 12),
      consentReceiptId: consentId,
    )!;

    expect(first['batch_id'], isNot(retry['batch_id']));
    expect(first['idempotency_key'], retry['idempotency_key']);
    expect(first['landmarks'], retry['landmarks']);
  });

  test('raw-and-derived mode refuses a missing encrypted object', () {
    expect(
      () => const AudioSearchArtifactBatchBuilder(config).build(
        index: index(),
        uploadMode: AudioSearchUploadMode.rawAndDerived,
        batchId: '30000000-0000-4000-8000-000000000001',
        durationMs: 2000,
        createdAt: DateTime.utc(2026, 9, 8, 12),
        consentReceiptId: consentId,
      ),
      throwsArgumentError,
    );
  });

  test('cloud admission rejects non-UUID event identities', () {
    expect(
      () => const AudioSearchArtifactBatchBuilder(config).build(
        index: index(id: 'event-local-1'),
        uploadMode: AudioSearchUploadMode.derivedSearch,
        batchId: '30000000-0000-4000-8000-000000000001',
        durationMs: 2000,
        createdAt: DateTime.utc(2026, 9, 8, 12),
        consentReceiptId: consentId,
      ),
      throwsArgumentError,
    );
  });
}
