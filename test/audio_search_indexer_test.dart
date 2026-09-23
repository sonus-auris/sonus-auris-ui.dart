import 'dart:math' as math;
import 'dart:typed_data';

import 'package:audio_dashcam/src/services/acoustic/audio_search_indexer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('FourierLandmarkExtractor', () {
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

    test('extracts deterministic compact Fourier landmarks', () {
      final samples = _syntheticSignal(16000, config.sampleRateHz);
      final extractor = FourierLandmarkExtractor(config);
      final first = extractor.extract(samples);
      final second = extractor.extract(samples);

      expect(first, isNotEmpty);
      expect(first.length, lessThanOrEqualTo(config.maximumLandmarks));
      expect(
        first.map((landmark) => landmark.toJson()).toList(),
        second.map((landmark) => landmark.toJson()).toList(),
      );
      expect(
        first.every(
          (landmark) => RegExp(r'^[0-9a-f]{16}$').hasMatch(landmark.hashHex),
        ),
        isTrue,
      );
      expect(
        first.every(
          (landmark) =>
              landmark.anchorOffsetMs >= 0 &&
              landmark.deltaTimeMs > 0 &&
              landmark.parameterDigest == config.parameterDigest,
        ),
        isTrue,
      );
    });

    test('an aligned query slice reproduces source landmarks at its offset', () {
      final samples = _syntheticSignal(16000, config.sampleRateHz);
      const queryStartSamples = 4096; // 64 exact hops.
      final query = Float64List.fromList(
        samples.sublist(queryStartSamples, queryStartSamples + 4096),
      );
      final extractor = FourierLandmarkExtractor(config);
      final sourceLandmarks = extractor.extract(samples);
      final queryLandmarks = extractor.extract(query);
      final sourceByCoordinate = <String>{
        for (final landmark in sourceLandmarks)
          _coordinateKey(landmark, landmark.anchorOffsetMs),
      };
      final expectedOffsetMs =
          ((queryStartSamples * 1000) / config.sampleRateHz).round();
      final aligned = queryLandmarks
          .where(
            (landmark) => sourceByCoordinate.contains(
              _coordinateKey(
                landmark,
                landmark.anchorOffsetMs + expectedOffsetMs,
              ),
            ),
          )
          .length;

      expect(queryLandmarks, isNotEmpty);
      expect(aligned / queryLandmarks.length, greaterThan(0.95));
    });

    test('silence produces no landmark postings', () {
      final extractor = FourierLandmarkExtractor(config);
      expect(extractor.extract(Float64List(4096)), isEmpty);
    });

    test('rejects non-finite, unnormalized, and oversized waveforms', () {
      final extractor = FourierLandmarkExtractor(config);
      final nonFinite = Float64List(config.fftSize)..[3] = double.nan;
      expect(() => extractor.extract(nonFinite), throwsArgumentError);

      final tooLoud = Float64List(config.fftSize)..[3] = 1.1;
      expect(() => extractor.extract(tooLoud), throwsArgumentError);

      final tooLarge = Float64List(config.maximumSamples + 1);
      expect(() => extractor.extract(tooLarge), throwsArgumentError);
    });
  });

  group('description and consent indexing', () {
    final retention = DateTime.utc(2026, 9, 14, 21);

    test('builds deterministic search terms from descriptions and labels', () {
      final document = AudioDescriptionIndexDocument(
        eventId: 'event-rattle',
        recordingId: 'recording-a',
        overlapGroupId: 'overlap-a',
        startOffsetMs: 12000,
        endOffsetMs: 18000,
        eventKind: 'machinery',
        languageTag: 'en',
        descriptorModel: 'device-captioner',
        descriptorModelVersion: '1.2.0',
        confidence: 0.92,
        indexGeneration: 'search-2026-09-07-v1',
        sourceRevision: 7,
        retentionExpiresAt: retention,
        description: '  Metallic RATTLE while the vehicle accelerates. ',
        transcriptExcerpt: 'The noise starts near the dashboard.',
        tags: const <String>['metal', 'vehicle'],
        entities: const <String>['dashboard'],
      );

      expect(document.searchTerms, contains('metallic rattle'));
      expect(document.searchTerms, contains('vehicle'));
      expect(document.searchTerms, contains('dashboard'));
      expect(document.searchTerms, contains('machinery'));
      final json = document.toJson(
        privacyScope: 'local_only',
        provenance: 'on_device',
      );
      expect(json['description'], contains('Metallic RATTLE'));
      expect(json['search_terms'], document.searchTerms);
      expect(json.containsKey('audio'), isFalse);
      expect(json.containsKey('samples'), isFalse);
    });

    test('keeps overlapping event layers independent', () {
      final first = _document(
        eventId: 'event-rattle',
        eventKind: 'machinery',
        startOffsetMs: 12000,
        endOffsetMs: 18000,
        retention: retention,
      );
      final second = _document(
        eventId: 'event-road',
        eventKind: 'traffic',
        startOffsetMs: 13000,
        endOffsetMs: 17000,
        retention: retention,
      );
      final index = OnDeviceAudioSearchIndex(
        recordingId: 'recording-a',
        indexGeneration: 'search-2026-09-07-v1',
        sourceRevision: 7,
        descriptions: <AudioDescriptionIndexDocument>[first, second],
        landmarks: const <AudioSearchLandmark>[],
      );

      expect(index.descriptions.map((event) => event.eventId), <String>[
        'event-rattle',
        'event-road',
      ]);
      expect(
        first.startOffsetMs < second.endOffsetMs &&
            second.startOffsetMs < first.endOffsetMs,
        isTrue,
      );
    });

    test('local-only artifacts cannot accidentally produce a cloud payload', () {
      final index = OnDeviceAudioSearchIndex(
        recordingId: 'recording-a',
        indexGeneration: 'search-2026-09-07-v1',
        sourceRevision: 7,
        descriptions: <AudioDescriptionIndexDocument>[
          _document(
            eventId: 'event-rattle',
            eventKind: 'machinery',
            startOffsetMs: 12000,
            endOffsetMs: 18000,
            retention: retention,
          ),
        ],
        landmarks: const <AudioSearchLandmark>[],
      );

      expect(
        index.toCloudDerivedPayload(
          uploadMode: AudioSearchUploadMode.localOnly,
        ),
        isNull,
      );
      expect(
        () => index.toCloudDerivedPayload(
          uploadMode: AudioSearchUploadMode.derivedSearch,
        ),
        throwsArgumentError,
      );
      final payload = index.toCloudDerivedPayload(
        uploadMode: AudioSearchUploadMode.derivedSearch,
        consentReceiptId: 'consent-derived-search-v1',
      );
      expect(payload, isNotNull);
      expect(payload!['upload_mode'], 'derived_search');
      expect(payload.containsKey('audio_bytes'), isFalse);
      expect(payload.containsKey('raw_audio'), isFalse);
      final layers = payload['event_layers']! as List<Object?>;
      expect(layers, hasLength(1));
      expect((layers.single! as Map<String, Object?>)['privacy_scope'], 'cloud_search');
    });
  });
}

Float64List _syntheticSignal(int length, int sampleRate) {
  final output = Float64List(length);
  for (var index = 0; index < length; index++) {
    final seconds = index / sampleRate;
    final block = (index ~/ 1024) % 5;
    final primaryHz = <double>[330, 440, 554.37, 659.25, 783.99][block];
    final secondaryHz = <double>[900, 1200, 1500, 1800, 2100][block];
    final envelope = 0.75 + 0.2 * math.sin(2 * math.pi * 2.5 * seconds);
    output[index] =
        envelope *
        (0.55 * math.sin(2 * math.pi * primaryHz * seconds) +
            0.25 * math.sin(2 * math.pi * secondaryHz * seconds));
  }
  return output;
}

String _coordinateKey(AudioSearchLandmark landmark, int anchorOffsetMs) =>
    '${landmark.hashHex}|$anchorOffsetMs|${landmark.anchorFrequencyBin}|'
    '${landmark.targetFrequencyBin}|${landmark.deltaTimeMs}';

AudioDescriptionIndexDocument _document({
  required String eventId,
  required String eventKind,
  required int startOffsetMs,
  required int endOffsetMs,
  required DateTime retention,
}) => AudioDescriptionIndexDocument(
  eventId: eventId,
  recordingId: 'recording-a',
  overlapGroupId: 'overlap-a',
  startOffsetMs: startOffsetMs,
  endOffsetMs: endOffsetMs,
  eventKind: eventKind,
  languageTag: 'en',
  descriptorModel: 'device-captioner',
  descriptorModelVersion: '1.2.0',
  confidence: 0.9,
  indexGeneration: 'search-2026-09-07-v1',
  sourceRevision: 7,
  retentionExpiresAt: retention,
  description: eventKind == 'machinery'
      ? 'metallic rattle while the vehicle accelerates'
      : 'road and tire noise under the rattle',
  tags: <String>[eventKind],
);
