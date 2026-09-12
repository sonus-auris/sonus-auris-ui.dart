import 'package:audio_dashcam/src/services/acoustic/audio_search_indexer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Fourier parameter serialization matches Rust and JavaScript v1', () {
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

    expect(config.minimumPeakPowerRatioPpb, 5000000);
    expect(
      config.canonicalParameters,
      'sonus-landmark-v1|8000|256|64|100|3000|5|2|5000000|6|1|12',
    );
    expect(
      config.parameterDigest,
      'bf2c23315837b659c8016195a857ff9497ced523d7bf15d01a7d7f0b9fcd1088',
    );
  });
}
