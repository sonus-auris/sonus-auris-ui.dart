import 'package:audio_dashcam/src/models/acoustic_detection.dart';
import 'package:audio_dashcam/src/services/acoustic/sleep_cycle_detector.dart';
import 'package:audio_dashcam/src/services/acoustic/spectral_features.dart';
import 'package:flutter_test/flutter_test.dart';

const _light = SpectralFrame(
  rms: 0.006,
  db: -48,
  centroidHz: 820,
  flatness: 0.62,
  crest: 4,
  rolloffHz: 1500,
  dominantHz: 220,
  lowBandRatio: 0.12,
  speechBandRatio: 0.22,
  totalPower: 1,
);

const _arousal = SpectralFrame(
  rms: 0.04,
  db: -28,
  centroidHz: 2400,
  flatness: 0.78,
  crest: 2,
  rolloffHz: 4300,
  dominantHz: 1300,
  lowBandRatio: 0.05,
  speechBandRatio: 0.58,
  totalPower: 1,
);

SleepCycleDetector _detector() => SleepCycleDetector(
  frameSeconds: 60,
  config: const SleepCycleConfig(
    sleepOnsetMinutes: 3,
    bucketSeconds: 60,
    maxGapMinutes: 5,
  ),
);

SleepCycleDetector _twoMinuteOnsetDetector() => SleepCycleDetector(
  frameSeconds: 60,
  config: const SleepCycleConfig(
    sleepOnsetMinutes: 2,
    bucketSeconds: 60,
    maxGapMinutes: 5,
  ),
);

bool _isCycle(AcousticDetection e) {
  if (e.kind != AcousticDetectionKind.sleepCycle &&
      e.kind != AcousticDetectionKind.sleepCycleAlarm) {
    return false;
  }
  final idx = e.details['cycleIndex'];
  return idx is int && idx >= 1;
}

bool _isOnset(AcousticDetection e) {
  return e.kind == AcousticDetectionKind.sleepCycle &&
      e.details['cycleIndex'] == 0;
}

void main() {
  final base = DateTime.utc(2026, 1, 1, 22);

  test('control: continuous sleep then arousal fires a cycle boundary', () {
    final d = _detector();
    final events = <AcousticDetection>[];
    for (var m = 0; m < 79; m++) {
      events.addAll(d.add(_light, base.add(Duration(minutes: m))));
    }
    // Arousal ~76 min after onset → a real cycle-1 boundary.
    events.addAll(d.add(_arousal, base.add(const Duration(minutes: 79))));
    events.addAll(d.add(_arousal, base.add(const Duration(minutes: 80))));
    events.addAll(d.flush());
    expect(events.where(_isCycle), isNotEmpty);
  });

  test('a long capture gap re-detects onset, suppressing a phantom cycle', () {
    final d = _detector();
    final events = <AcousticDetection>[];
    // ~40 min of sleep, then a 40-min capture gap (call/interruption), then an
    // arousal. Without gap handling this would look like a ~76-min cycle.
    for (var m = 0; m < 40; m++) {
      events.addAll(d.add(_light, base.add(Duration(minutes: m))));
    }
    events.addAll(d.add(_arousal, base.add(const Duration(minutes: 80))));
    events.addAll(d.add(_arousal, base.add(const Duration(minutes: 81))));
    events.addAll(d.flush());
    expect(events.where(_isCycle), isEmpty);
  });

  test('drops a bounded out-of-order frame from an already-closed bucket', () {
    final d = _twoMinuteOnsetDetector();
    final events = <AcousticDetection>[];

    // Advancing to minute 1 closes the first quiet bucket and opens the next.
    events.addAll(d.add(_light, base));
    events.addAll(d.add(_light, base.add(const Duration(minutes: 1))));

    // This late arousal callback belongs to the already-closed first bucket. It
    // must be discarded, not folded into the minute-1 quiet bucket where it
    // would suppress otherwise-valid sleep onset.
    events.addAll(d.add(_arousal, base.add(const Duration(seconds: 30))));
    events.addAll(d.add(_light, base.add(const Duration(minutes: 2))));
    events.addAll(d.flush());

    expect(events.where(_isOnset), hasLength(1));
  });

  test('preserves out-of-order frames that remain in the active bucket', () {
    final d = _twoMinuteOnsetDetector();
    final events = <AcousticDetection>[];

    // Both callbacks belong to the first still-open minute. The arousal arrives
    // after the later quiet callback but remains valid evidence for that bucket.
    events.addAll(d.add(_light, base.add(const Duration(seconds: 40))));
    events.addAll(d.add(_arousal, base.add(const Duration(seconds: 10))));
    events.addAll(d.add(_light, base.add(const Duration(minutes: 1))));
    events.addAll(d.add(_light, base.add(const Duration(minutes: 2))));
    events.addAll(d.flush());

    final onset = events.where(_isOnset).single;
    expect(onset.startedAtUtc, base.add(const Duration(minutes: 1)));
  });

  test('same-bucket reordering keeps the gap high-water mark monotonic', () {
    final d = _twoMinuteOnsetDetector();
    final events = <AcousticDetection>[];

    // Establish one sleep onset, then advance the high-water mark to 5:40.
    events.addAll(d.add(_light, base));
    events.addAll(d.add(_light, base.add(const Duration(minutes: 1))));
    events.addAll(d.add(_light, base.add(const Duration(minutes: 2))));
    events.addAll(
      d.add(_light, base.add(const Duration(minutes: 5, seconds: 40))),
    );

    // This callback is valid in the active 5:00 bucket but must not move the
    // high-water mark backward to 5:01. The following 10:20 callback is only
    // 4:40 after the true high-water mark and therefore must not reset sleep.
    events.addAll(
      d.add(_light, base.add(const Duration(minutes: 5, seconds: 1))),
    );
    events.addAll(
      d.add(_light, base.add(const Duration(minutes: 10, seconds: 20))),
    );
    events.addAll(
      d.add(_light, base.add(const Duration(minutes: 11, seconds: 20))),
    );
    events.addAll(
      d.add(_light, base.add(const Duration(minutes: 12, seconds: 20))),
    );
    events.addAll(d.flush());

    expect(events.where(_isOnset), hasLength(1));
  });

  test('a large backward clock jump resets and accepts the new time origin', () {
    final d = _detector();
    final events = <AcousticDetection>[];
    final later = base.add(const Duration(hours: 2));

    for (var m = 0; m < 4; m++) {
      events.addAll(d.add(_light, later.add(Duration(minutes: m))));
    }
    // A wall-clock correction beyond maxGap starts a fresh estimate rather than
    // being treated as a stale callback forever.
    for (var m = 0; m < 4; m++) {
      events.addAll(d.add(_light, base.add(Duration(minutes: m))));
    }
    events.addAll(d.flush());

    expect(events.where(_isOnset), hasLength(2));
  });
}
