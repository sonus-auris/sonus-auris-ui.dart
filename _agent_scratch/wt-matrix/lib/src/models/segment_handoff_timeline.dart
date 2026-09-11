/// Canonical sample-timeline placement for a replacement recording block.
///
/// Native recorder callbacks are not reliable wall-clock anchors: Android can
/// batch or delay them while two AudioRecord clients overlap. The bytes in the
/// replacement buffer are concrete captured PCM, so their sample duration is
/// the honest overlap to place immediately before the old block's finalized
/// sample endpoint.
class SegmentHandoffTimeline {
  const SegmentHandoffTimeline({
    required this.replacementStartedAtUtc,
    required this.overlap,
  });

  final DateTime replacementStartedAtUtc;
  final Duration overlap;

  static SegmentHandoffTimeline align({
    required DateTime? oldStartedAtUtc,
    required DateTime oldEndedAtUtc,
    required Duration bufferedPcmDuration,
  }) {
    final ended = oldEndedAtUtc.toUtc();
    final buffered = bufferedPcmDuration.isNegative
        ? Duration.zero
        : bufferedPcmDuration;
    final oldDuration = oldStartedAtUtc == null
        ? buffered
        : ended.difference(oldStartedAtUtc.toUtc());
    final availableOldAudio = oldDuration.isNegative
        ? Duration.zero
        : oldDuration;
    final overlap = buffered <= availableOldAudio
        ? buffered
        : availableOldAudio;
    return SegmentHandoffTimeline(
      replacementStartedAtUtc: ended.subtract(overlap),
      overlap: overlap,
    );
  }
}
