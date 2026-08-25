// Covers the position <-> cursor mapping the scrubber depends on.
//
// These properties were also checked exhaustively outside Dart, because no
// Dart toolchain was reachable when they were written: a line-for-line Python
// transliteration of `playback_timeline.dart` was run over ~40k randomised
// timelines asserting totality, both round-trip directions, monotonicity,
// clamping and zero-length skipping. That run found two real defects, both
// fixed and both pinned below (`clipFor` producing an offset past EOF, and
// `forRange` admitting segments the range does not touch). The cases here are
// the named ones; the exhaustive sweep is the safety net behind them.
import 'package:audio_dashcam/src/models/recording_segment.dart';
import 'package:audio_dashcam/src/services/playback_timeline.dart';
import 'package:flutter_test/flutter_test.dart';

const _epoch = 1700000000;

DateTime _at(int seconds) =>
    DateTime.fromMillisecondsSinceEpoch((_epoch + seconds) * 1000, isUtc: true);

RecordingSegment _segment(
  String id,
  int startSecond,
  int durationSeconds, {
  int overlapSeconds = 0,
  int sampleRate = 16000,
}) {
  return RecordingSegment(
    id: id,
    startedAtUtc: _at(startSecond),
    endedAtUtc: _at(startSecond + durationSeconds),
    byteSize: 0,
    uploadStatus: SegmentUploadStatus.localOnly,
    localPath: '/tmp/$id.wav',
    sampleRate: sampleRate,
    channels: 1,
    sampleCount: durationSeconds * sampleRate,
    overlapSamples: overlapSeconds * sampleRate,
  );
}

PlaybackTimeline _threeMinutes() =>
    PlaybackTimeline.forSegments(<RecordingSegment>[
      _segment('a', 0, 60),
      _segment('b', 60, 60),
      _segment('c', 120, 60),
    ]);

void main() {
  group('PlaybackTimeline', () {
    test('total is the sum of its entries', () {
      expect(_threeMinutes().total, const Duration(minutes: 3));
    });

    test('an empty timeline locates nothing', () {
      const timeline = PlaybackTimeline.empty();
      expect(timeline.locate(Duration.zero), isNull);
      expect(timeline.total, Duration.zero);
      expect(timeline.isEmpty, isTrue);
    });

    test('locate resolves a position to the entry containing it', () {
      final timeline = _threeMinutes();
      expect(timeline.locate(Duration.zero)!.index, 0);
      expect(timeline.locate(const Duration(seconds: 59))!.index, 0);
      expect(timeline.locate(const Duration(seconds: 60))!.index, 1);
      expect(timeline.locate(const Duration(seconds: 150))!.index, 2);
    });

    test('locate clamps rather than refusing an out-of-range position', () {
      final timeline = _threeMinutes();
      final before = timeline.locate(const Duration(seconds: -30))!;
      expect(before.index, 0);
      expect(before.offset, Duration.zero);

      final after = timeline.locate(const Duration(hours: 9))!;
      expect(after.index, 2);
      expect(after.offset, const Duration(minutes: 1));
      expect(timeline.positionOf(after), timeline.total);
    });

    test('positionOf inverts locate for every entry boundary', () {
      final timeline = _threeMinutes();
      for (var second = 0; second <= 180; second += 1) {
        final position = Duration(seconds: second);
        final cursor = timeline.locate(position)!;
        expect(
          timeline.positionOf(cursor),
          position,
          reason: 'round trip failed at ${second}s',
        );
        expect(
          timeline.locate(timeline.positionOf(cursor)),
          cursor,
          reason: 'cursor round trip failed at ${second}s',
        );
      }
    });

    test('a cursor offset never exceeds its own entry', () {
      final timeline = _threeMinutes();
      for (var second = 0; second <= 180; second += 7) {
        final cursor = timeline.locate(Duration(seconds: second))!;
        expect(
          cursor.offset,
          lessThanOrEqualTo(timeline.entries[cursor.index].duration),
        );
      }
    });

    test('zero-length entries are skipped', () {
      final timeline = PlaybackTimeline(<PlaybackEntry>[
        PlaybackEntry(
          segmentId: 'empty',
          startedAtUtc: _at(0),
          sourceOffset: Duration.zero,
          duration: Duration.zero,
        ),
        PlaybackEntry(
          segmentId: 'real',
          startedAtUtc: _at(0),
          sourceOffset: Duration.zero,
          duration: const Duration(seconds: 30),
        ),
      ]);
      final cursor = timeline.locate(Duration.zero)!;
      expect(
        timeline.entries[cursor.index].segmentId,
        'real',
        reason: 'a scrub must not come to rest in a zero-length entry',
      );
    });

    test('wallClockAt reports the real time of day at a position', () {
      final timeline = _threeMinutes();
      expect(timeline.wallClockAt(const Duration(seconds: 90)), _at(90));
      expect(timeline.wallClockAt(Duration.zero), _at(0));
    });

    test('overlap is trimmed, so the timeline is gapless', () {
      // Each segment stores 2s of overlap ahead of its canonical start; the
      // timeline must play only the canonical part or the audio stutters.
      final timeline = PlaybackTimeline.forSegments(<RecordingSegment>[
        _segment('a', 0, 60, overlapSeconds: 2),
        _segment('b', 60, 60, overlapSeconds: 2),
      ]);
      expect(timeline.total, const Duration(minutes: 2));
      expect(timeline.entries[0].sourceOffset, const Duration(seconds: 2));
      expect(timeline.startOf(1), const Duration(minutes: 1));
    });

    test('positionOfSegment finds a row in the loaded playlist', () {
      final timeline = _threeMinutes();
      expect(timeline.positionOfSegment('b'), const Duration(minutes: 1));
      expect(timeline.positionOfSegment('nope'), isNull);
    });
  });

  group('PlaybackTimeline.forRange', () {
    test('clips the first and last segments to the requested bounds', () {
      final timeline = PlaybackTimeline.forRange(
        <RecordingSegment>[_segment('a', 0, 60), _segment('b', 60, 60)],
        _at(30),
        _at(90),
      );
      expect(timeline.total, const Duration(minutes: 1));
      expect(timeline.entries.first.sourceOffset, const Duration(seconds: 30));
      expect(timeline.entries.first.startedAtUtc, _at(30));
      expect(timeline.entries.last.duration, const Duration(seconds: 30));
    });

    test('excludes segments the range does not touch', () {
      // Regression: `forRange` used to map over whatever it was handed, so a
      // non-overlapping segment produced an entry whose sourceOffset pointed
      // past the end of its own file. The timeline then had entries the player
      // did not, and every position past the first divergence was wrong.
      final timeline = PlaybackTimeline.forRange(
        <RecordingSegment>[
          _segment('early', 0, 60),
          _segment('wanted', 600, 60),
          _segment('late', 3600, 60),
        ],
        _at(600),
        _at(660),
      );
      expect(timeline.length, 1);
      expect(timeline.entries.single.segmentId, 'wanted');
    });

    test('clipFor never points past the end of the recording', () {
      // Regression: a range starting after a segment ended produced
      // fromStart > canonicalDuration, which would be handed straight to
      // ClippingAudioSource.
      final segment = _segment('a', 0, 60);
      final clip = PlaybackTimeline.clipFor(segment, _at(9999), _at(10059));
      expect(clip.fromStart, lessThanOrEqualTo(segment.canonicalDuration));
      expect(
        clip.fromStart + clip.duration,
        lessThanOrEqualTo(segment.canonicalDuration),
      );
    });

    test('a range that matches nothing yields an empty timeline', () {
      final timeline = PlaybackTimeline.forRange(
        <RecordingSegment>[_segment('a', 0, 60)],
        _at(5000),
        _at(5060),
      );
      expect(timeline.isEmpty, isTrue);
    });
  });
}
