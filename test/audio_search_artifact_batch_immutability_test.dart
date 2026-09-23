import 'package:audio_dashcam/src/services/acoustic/audio_search_artifact_batch.dart';
import 'package:audio_dashcam/src/services/acoustic/audio_search_indexer.dart';
import 'package:flutter_test/flutter_test.dart';

const recordingId = '20000000-0000-4000-8000-000000000001';
const objectId = '21000000-0000-4000-8000-000000000001';
const fragmentId = '60000000-0000-4000-8000-000000000001';
const keyEnvelopeId = '50000000-0000-4000-8000-000000000001';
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

  OnDeviceAudioSearchIndex index() => OnDeviceAudioSearchIndex(
        recordingId: recordingId,
        indexGeneration: 'generation-2026-09-08',
        sourceRevision: 7,
        descriptions: const <AudioDescriptionIndexDocument>[],
        landmarks: const <AudioSearchLandmark>[],
      );

  test('caller-owned nested input cannot drift after digest binding', () {
    final fragment = <String, Object?>{
      'fragment_id': fragmentId,
      'source_interval': <String, Object?>{
        'start_ms': 0,
        'end_ms': 2000,
      },
      'byte_range': <String, Object?>{
        'start_byte': 0,
        'end_byte': 1023,
      },
      'ciphertext_sha256':
          'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
    };
    final fragments = <Object?>[fragment];
    final audioObject = <String, Object?>{
      'object_id': objectId,
      'recording_id': recordingId,
      'provider': 'r2',
      'opaque_bucket_ref': 'bucket:primary-audio',
      'opaque_object_ref': 'object:immutable-ciphertext',
      'storage_version': 'v1',
      'ciphertext_sha256':
          'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      'content_type': 'audio/ogg',
      'codec': 'opus',
      'sample_rate_hz': 8000,
      'channels': 1,
      'duration_ms': 2000,
      'key_envelope_id': keyEnvelopeId,
      'fragments': fragments,
    };
    final inputs = <Map<String, Object?>>[audioObject];

    final payload = const AudioSearchArtifactBatchBuilder(config).build(
      index: index(),
      uploadMode: AudioSearchUploadMode.rawAndDerived,
      batchId: '30000000-0000-4000-8000-000000000001',
      durationMs: 2000,
      createdAt: DateTime.utc(2026, 9, 8, 12),
      consentReceiptId: consentId,
      audioObjects: inputs,
    )!;
    final boundDigest = payload['idempotency_key'];

    audioObject['provider'] = 's3';
    fragment['ciphertext_sha256'] =
        'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';
    fragments.add(<String, Object?>{'mutated': true});
    inputs.clear();

    final frozenObject = ((payload['audio_objects']! as List).single as Map)
        .cast<String, Object?>();
    final frozenFragment = ((frozenObject['fragments']! as List).single as Map)
        .cast<String, Object?>();
    expect(frozenObject['provider'], 'r2');
    expect(
      frozenFragment['ciphertext_sha256'],
      'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
    );
    expect(payload['idempotency_key'], boundDigest);
  });

  test('returned nested protocol values are unmodifiable', () {
    final payload = const AudioSearchArtifactBatchBuilder(config).build(
      index: index(),
      uploadMode: AudioSearchUploadMode.derivedSearch,
      batchId: '30000000-0000-4000-8000-000000000001',
      durationMs: 2000,
      createdAt: DateTime.utc(2026, 9, 8, 12),
      consentReceiptId: consentId,
      embeddings: <Map<String, Object?>>[
        <String, Object?>{
          'embedding_id': 'a0000000-0000-4000-8000-000000000001',
          'values': <Object?>[1.0, 0.0],
        },
      ],
    )!;

    expect(
      () => payload['recording_id'] = 'other',
      throwsUnsupportedError,
    );
    final embeddings = payload['embeddings']! as List;
    expect(
      () => embeddings.add(<String, Object?>{}),
      throwsUnsupportedError,
    );
    final embedding = embeddings.single as Map;
    expect(
      () => embedding['embedding_id'] = 'other',
      throwsUnsupportedError,
    );
    final values = embedding['values']! as List;
    expect(() => values[0] = 0.0, throwsUnsupportedError);
  });
}
