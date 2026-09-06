import 'package:audio_dashcam/src/models/segment_handoff_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('replacement PCM overlaps the finalized old sample timeline', () {
    final oldStarted = DateTime.utc(2026, 8, 14, 17, 19, 46, 588);
    final oldEnded = DateTime.utc(2026, 8, 14, 17, 20, 3, 388);

    final timeline = SegmentHandoffTimeline.align(
      oldStartedAtUtc: oldStarted,
      oldEndedAtUtc: oldEnded,
      bufferedPcmDuration: const Duration(milliseconds: 301),
    );

    expect(timeline.overlap, const Duration(milliseconds: 301));
    expect(
      timeline.replacementStartedAtUtc,
      DateTime.utc(2026, 8, 14, 17, 20, 3, 87),
    );
    expect(timeline.replacementStartedAtUtc.isAfter(oldEnded), isFalse);
  });

  test('overlap never claims more audio than the old block contains', () {
    final oldStarted = DateTime.utc(2026, 8, 14, 12);
    final oldEnded = oldStarted.add(const Duration(milliseconds: 80));

    final timeline = SegmentHandoffTimeline.align(
      oldStartedAtUtc: oldStarted,
      oldEndedAtUtc: oldEnded,
      bufferedPcmDuration: const Duration(milliseconds: 500),
    );

    expect(timeline.overlap, const Duration(milliseconds: 80));
    expect(timeline.replacementStartedAtUtc, oldStarted);
  });

  test('clock rollback cannot create a negative overlap', () {
    final oldStarted = DateTime.utc(2026, 8, 14, 12, 0, 1);
    final oldEnded = DateTime.utc(2026, 8, 14, 12);

    final timeline = SegmentHandoffTimeline.align(
      oldStartedAtUtc: oldStarted,
      oldEndedAtUtc: oldEnded,
      bufferedPcmDuration: const Duration(milliseconds: 500),
    );

    expect(timeline.overlap, Duration.zero);
    expect(timeline.replacementStartedAtUtc, oldEnded);
  });
}
