// Pure wall-clock <-> playlist mapping for stitched playback.
//
// Playback never plays "a file". It plays an ordered run of clipped sources
// (a single segment, a wall-clock range spanning several segments, or the whole
// rolling window), and the user scrubs across that run as if it were one
// continuous track. This file owns that arithmetic and nothing else: no
// player, no futures, no clock. It is deliberately total -- every position in
// `[0, total]` maps to exactly one cursor, and every cursor maps back to the
// position it came from -- because the seek path has no sensible failure mode.
//
// Formal model: formal/playback_session.qnt (`timeline_mapping_is_total`,
// `mapping_roundtrips`, `cursor_offset_within_entry`).

import '../models/recording_segment.dart';

/// One clipped source in the playlist, in play order.
///
/// [sourceOffset] is where this entry starts *inside the file* -- the segment's
/// own `trimStart` plus any clipping imposed by a requested range. [duration]
/// is how much of the file this entry contributes. [startedAtUtc] is the
/// wall-clock instant of this entry's first played sample, so a timeline
/// position can be reported back to the user as a real time of day.
class PlaybackEntry {
  const PlaybackEntry({
    required this.segmentId,
    required this.startedAtUtc,
    required this.sourceOffset,
    required this.duration,
  });

  final String segmentId;
  final DateTime startedAtUtc;
  final Duration sourceOffset;
  final Duration duration;

  @override
  String toString() =>
      'PlaybackEntry($segmentId, from $sourceOffset, for $duration)';
}

/// A resolved position: which entry in the playlist, and how far into it.
class PlaybackCursor {
  const PlaybackCursor({required this.index, required this.offset});

  /// Index into [PlaybackTimeline.entries]. Also the `just_audio` playlist
  /// index, because the playlist is built from the same list in the same order.
  final int index;

  /// Offset from the start of the entry, not from the start of the file. The
  /// player is asked to seek to `entry.sourceOffset + offset` only when the
  /// source is unclipped; a `ClippingAudioSource` already has the offset baked
  /// in and takes [offset] directly.
  final Duration offset;

  @override
  bool operator ==(Object other) =>
      other is PlaybackCursor && other.index == index && other.offset == offset;

  @override
  int get hashCode => Object.hash(index, offset);

  @override
  String toString() => 'PlaybackCursor($index, +$offset)';
}

/// The stitched playlist as one continuous, scrubbable track.
class PlaybackTimeline {
  PlaybackTimeline(List<PlaybackEntry> entries)
    : entries = List<PlaybackEntry>.unmodifiable(entries),
      _starts = _cumulativeStarts(entries),
      total = _sumDurations(entries);

  const PlaybackTimeline.empty()
    : entries = const <PlaybackEntry>[],
      _starts = const <Duration>[],
      total = Duration.zero;

  final List<PlaybackEntry> entries;
  final List<Duration> _starts;

  /// Sum of every entry's duration. The scrubber's maximum.
  final Duration total;

  bool get isEmpty => entries.isEmpty;
  bool get isNotEmpty => entries.isNotEmpty;
  int get length => entries.length;

  /// Timeline position at which [index] begins.
  Duration startOf(int index) {
    if (index < 0 || index >= _starts.length) return Duration.zero;
    return _starts[index];
  }

  /// Resolve a timeline position to a playlist cursor.
  ///
  /// [position] is clamped into `[0, total]` rather than rejected: a scrubber
  /// drag, a rounding error in a reported position, and a seek issued against a
  /// timeline that has since shortened all legitimately land outside the range,
  /// and none of them is a reason to refuse to play.
  ///
  /// Zero-length entries are skipped: they occupy no position, so a scrub can
  /// never come to rest inside one.
  PlaybackCursor? locate(Duration position) {
    if (entries.isEmpty) return null;
    final clamped = _clamp(position, Duration.zero, total);

    // Greatest index whose start is <= clamped. Entries are non-decreasing in
    // start, so this is a binary search; ties (zero-length entries) resolve to
    // the later index, which is what skipping them means.
    var low = 0;
    var high = entries.length - 1;
    var found = 0;
    while (low <= high) {
      final mid = (low + high) >> 1;
      if (_starts[mid] <= clamped) {
        found = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }

    final offset = _clamp(
      clamped - _starts[found],
      Duration.zero,
      entries[found].duration,
    );
    return PlaybackCursor(index: found, offset: offset);
  }

  /// Inverse of [locate]. `locate(positionOf(c))` returns `c` for every cursor
  /// that [locate] can produce.
  Duration positionOf(PlaybackCursor cursor) {
    if (cursor.index < 0 || cursor.index >= entries.length) {
      return Duration.zero;
    }
    final offset = _clamp(
      cursor.offset,
      Duration.zero,
      entries[cursor.index].duration,
    );
    return _clamp(_starts[cursor.index] + offset, Duration.zero, total);
  }

  /// Wall-clock instant of a timeline position, for the "what time was this?"
  /// label under the scrubber. Null only when the timeline is empty.
  DateTime? wallClockAt(Duration position) {
    final cursor = locate(position);
    if (cursor == null) return null;
    return entries[cursor.index].startedAtUtc.add(cursor.offset);
  }

  /// Timeline position where a given segment begins, or null if it is not in
  /// this playlist. Used to jump the scrubber when a row is tapped while a
  /// wider window is already loaded.
  Duration? positionOfSegment(String segmentId) {
    for (var i = 0; i < entries.length; i++) {
      if (entries[i].segmentId == segmentId) return _starts[i];
    }
    return null;
  }

  /// Build the timeline for a whole-window playlist: every segment in order,
  /// each contributing its canonical (overlap-trimmed) duration.
  static PlaybackTimeline forSegments(List<RecordingSegment> segments) {
    final entries = <PlaybackEntry>[];
    for (final segment in segments) {
      entries.add(
        PlaybackEntry(
          segmentId: segment.id,
          startedAtUtc: segment.startedAtUtc,
          sourceOffset: segment.trimStart,
          duration: segment.canonicalDuration,
        ),
      );
    }
    return PlaybackTimeline(entries);
  }

  /// Build the timeline for a wall-clock range, clipping the first and last
  /// segments to the requested bounds.
  ///
  /// Mirrors `PlaybackService._rangeSourceForSegment` exactly -- if the two ever
  /// disagree, the scrubber lies about where it is. The shared arithmetic lives
  /// here and that method delegates to [clipFor].
  static PlaybackTimeline forRange(
    List<RecordingSegment> segments,
    DateTime startUtc,
    DateTime endUtc,
  ) {
    final entries = <PlaybackEntry>[];
    for (final segment in segments) {
      // Skip segments the range does not touch. `PlaybackService.playRange`
      // filters on exactly this predicate before building sources; if the two
      // disagree, the timeline gains entries the player does not have and every
      // position past the first divergence is wrong.
      if (!segment.endedAtUtc.isAfter(startUtc) ||
          !segment.startedAtUtc.isBefore(endUtc)) {
        continue;
      }
      final clip = clipFor(segment, startUtc, endUtc);
      if (clip.duration <= Duration.zero) continue;
      entries.add(
        PlaybackEntry(
          segmentId: segment.id,
          startedAtUtc: segment.startedAtUtc.add(clip.fromStart),
          sourceOffset: segment.trimStart + clip.fromStart,
          duration: clip.duration,
        ),
      );
    }
    return PlaybackTimeline(entries);
  }

  /// The intersection of a segment's own span with `[startUtc, endUtc]`,
  /// expressed as an offset from the segment's start plus a duration.
  static PlaybackClip clipFor(
    RecordingSegment segment,
    DateTime startUtc,
    DateTime endUtc,
  ) {
    final canonical = segment.canonicalDuration;

    // Clamp into the segment. A range that starts after this segment ended
    // would otherwise produce an offset past EOF, which `ClippingAudioSource`
    // would be handed verbatim. `forRange` filters that case out, but this is
    // public and the arithmetic must be safe on its own.
    var fromStart = startUtc.isAfter(segment.startedAtUtc)
        ? startUtc.difference(segment.startedAtUtc)
        : Duration.zero;
    if (fromStart > canonical) fromStart = canonical;

    final toEnd = endUtc.isBefore(segment.endedAtUtc)
        ? endUtc.difference(segment.startedAtUtc)
        : canonical;
    var duration = toEnd - fromStart;
    if (duration <= Duration.zero) {
      duration = canonical - fromStart;
    }
    if (duration <= Duration.zero) {
      duration = Duration.zero;
    }
    if (fromStart + duration > canonical) {
      duration = canonical - fromStart;
    }
    return PlaybackClip(fromStart: fromStart, duration: duration);
  }

  static List<Duration> _cumulativeStarts(List<PlaybackEntry> entries) {
    final starts = <Duration>[];
    var running = Duration.zero;
    for (final entry in entries) {
      starts.add(running);
      running += entry.duration;
    }
    return List<Duration>.unmodifiable(starts);
  }

  static Duration _sumDurations(List<PlaybackEntry> entries) {
    var running = Duration.zero;
    for (final entry in entries) {
      running += entry.duration;
    }
    return running;
  }

  static Duration _clamp(Duration value, Duration low, Duration high) {
    if (value < low) return low;
    if (value > high) return high;
    return value;
  }
}

/// A segment clipped to a requested wall-clock range.
class PlaybackClip {
  const PlaybackClip({required this.fromStart, required this.duration});

  /// Offset from the segment's `startedAtUtc` at which the clip begins.
  final Duration fromStart;

  /// How long the clip plays for.
  final Duration duration;
}
