import 'package:audio_dashcam/src/services/acoustic/audio_search_artifact_batch.dart';
import 'package:audio_dashcam/src/services/acoustic/audio_search_indexer.dart';
import 'package:flutter_test/flutter_test.dart';

const recordingId = '20000000-0000-4000-8000-000000000001';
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
  const builder = AudioSearchArtifactBatchBuilder(config);

  OnDeviceAudioSearchIndex index() => OnDeviceAudioSearchIndex(
        recordingId: recordingId,
        indexGeneration: 'generation-2026-09-08',
        sourceRevision: 7,
        descriptions: const <AudioDescriptionIndexDocument>[],
        landmarks: const <AudioSearchLandmark>[],
      );

  Map<String, Object?> build({
    DateTime? createdAt,
    List<Map<String, Object?>> embeddings = const <Map<String, Object?>>[],
    List<Map<String, Object?>> audioObjects = const <Map<String, Object?>>[],
    AudioSearchUploadMode uploadMode = AudioSearchUploadMode.derivedSearch,
  }) =>
      builder.build(
        index: index(),
        uploadMode: uploadMode,
        batchId: '30000000-0000-4000-8000-000000000001',
        durationMs: 2000,
        createdAt: createdAt ?? DateTime.utc(2026, 9, 8, 12),
        consentReceiptId: consentId,
        embeddings: embeddings,
        audioObjects: audioObjects,
      )!;

  test('nested server-derived ownership cannot be smuggled through vectors', () {
    expect(
      () => build(
        embeddings: <Map<String, Object?>>[
          <String, Object?>{
            'embedding_id': 'a0000000-0000-4000-8000-000000000001',
            'metadata': <String, Object?>{
              'user_id': '10000000-0000-4000-8000-000000000001',
            },
          },
        ],
      ),
      throwsArgumentError,
    );
  });

  test('provider credentials and bearer URLs cannot enter audio objects', () {
    for (final forbidden in <String>[
      'credentials',
      'secret_access_key',
      'presigned_url',
      'bearer_url',
      'decryption_key',
      'plaintext_audio',
      'audio_bytes',
    ]) {
      expect(
        () => build(
          uploadMode: AudioSearchUploadMode.rawAndDerived,
          audioObjects: <Map<String, Object?>>[
            <String, Object?>{
              'object_id': '20000000-0000-4000-8000-000000000002',
              forbidden: 'must-not-leave-device',
            },
          ],
        ),
        throwsArgumentError,
        reason: forbidden,
      );
    }
  });

  test('nested caller collections are copied and deeply immutable', () {
    final values = <Object?>[0.25, 0.75];
    final metadata = <String, Object?>{'values': values};
    final embedding = <String, Object?>{
      'embedding_id': 'a0000000-0000-4000-8000-000000000001',
      'metadata': metadata,
    };
    final payload = build(embeddings: <Map<String, Object?>>[embedding]);

    values.add(1.0);
    metadata['late'] = true;
    embedding['late'] = true;

    final frozenEmbedding = ((payload['embeddings']! as List).single as Map)
        .cast<String, Object?>();
    final frozenMetadata =
        (frozenEmbedding['metadata']! as Map).cast<String, Object?>();
    final frozenValues = frozenMetadata['values']! as List;
    expect(frozenValues, <Object?>[0.25, 0.75]);
    expect(frozenMetadata.containsKey('late'), isFalse);
    expect(frozenEmbedding.containsKey('late'), isFalse);
    expect(() => frozenValues.add(1.0), throwsUnsupportedError);
    expect(() => frozenMetadata['late'] = true, throwsUnsupportedError);
  });

  test('immutable creation time participates in semantic idempotency', () {
    final first = build(createdAt: DateTime.utc(2026, 9, 8, 12));
    final changed = build(createdAt: DateTime.utc(2026, 9, 8, 12, 0, 1));
    expect(first['idempotency_key'], isNot(changed['idempotency_key']));
  });
}
