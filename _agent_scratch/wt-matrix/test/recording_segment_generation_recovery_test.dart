// Recovery of upload-generation state from a damaged persisted index.
//
// The states exercised here are ones no running process can write: a live
// attempt whose generation is at or below the last acknowledged one.
// `SegmentUploadStateMachine.begin` clamps every generation it allocates above
// both counters, and `succeed`/`fail` clear the active one, so in-process the
// invariant is forced. Only the persistence boundary can break it — a torn
// write, a downgrade to a build that predates these fields, or a hand-edited
// index.
//
// It matters because `succeed()`'s only guard is
// `activeUploadGeneration == generation`. A late success carrying the stale
// generation satisfies that guard and overwrites a *newer* durable
// acknowledgement with an older one.
//
// `formal/upload_generation_model.py` enumerates all 24 such persisted states
// exhaustively; these cases are the readable witnesses for the same property.
import 'package:audio_dashcam/src/models/recording_segment.dart';
import 'package:audio_dashcam/src/services/segment_upload_state_machine.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _json({
  required int next,
  required int active,
  required int acknowledged,
  String status = 'uploading',
}) {
  return <String, dynamic>{
    'id': 'seg-1',
    'startedAtUtc': '2026-08-23T12:00:00.000Z',
    'endedAtUtc': '2026-08-23T12:00:30.000Z',
    'byteSize': 1024,
    'uploadStatus': status,
    'localPath': '/tmp/seg-1.m4a',
    'nextUploadGeneration': next,
    'activeUploadGeneration': active,
    'acknowledgedUploadGeneration': acknowledged,
  };
}

void main() {
  group('RecordingSegment.fromJson generation recovery', () {
    test('drops a live generation that is below the acknowledged one', () {
      final segment = RecordingSegment.fromJson(
        _json(next: 1, active: 1, acknowledged: 2),
      );
      // The impossible claim to upload authority is discarded, so a late
      // result carrying generation 1 will stutter rather than commit.
      expect(segment.activeUploadGeneration, 0);
      expect(segment.acknowledgedUploadGeneration, 2);
    });

    test('drops a live generation equal to the acknowledged one', () {
      final segment = RecordingSegment.fromJson(
        _json(next: 1, active: 2, acknowledged: 2),
      );
      expect(segment.activeUploadGeneration, 0);
    });

    test('a late success cannot regress a durable acknowledgement', () {
      final recovered = RecordingSegment.fromJson(
        _json(next: 1, active: 1, acknowledged: 2),
      );
      // This is the exact trace formal/upload_generation_model.py reports when
      // the clamp is removed.
      final late = SegmentUploadStateMachine.succeed(
        current: recovered,
        generation: 1,
        remoteKey: 'late/key',
        uploadedAtUtc: DateTime.utc(2026, 8, 23, 12, 1),
      );
      expect(late.acknowledgedUploadGeneration, 2);
      expect(late.uploadStatus, isNot(SegmentUploadStatus.uploaded));
      expect(identical(late, recovered) || late == recovered, isTrue,
          reason: 'a stale generation must stutter, not commit');
    });

    test('preserves generation monotonicity across the clamp', () {
      // The discarded generation must still not be reissued: `begin` allocates
      // above `nextUploadGeneration`, so that counter has to remember the
      // damaged index used 5 even though the claim to it was dropped.
      final segment = RecordingSegment.fromJson(
        _json(next: 1, active: 5, acknowledged: 6),
      );
      expect(segment.activeUploadGeneration, 0);
      expect(segment.nextUploadGeneration, greaterThan(6));

      final begun = SegmentUploadStateMachine.begin(segment);
      expect(begun.activeUploadGeneration, greaterThan(6));
    });

    test('leaves a legitimate in-flight generation alone', () {
      // The clamp must be narrow. `loadSegments()` also runs mid-process
      // inside AppController._commitSegmentMutation, and clearing a genuinely
      // live generation there would make the in-flight upload's `succeed()`
      // stutter and silently drop a completed upload.
      final segment = RecordingSegment.fromJson(
        _json(next: 4, active: 3, acknowledged: 2),
      );
      expect(segment.activeUploadGeneration, 3);

      final committed = SegmentUploadStateMachine.succeed(
        current: segment,
        generation: 3,
        remoteKey: 'remote/key',
        uploadedAtUtc: DateTime.utc(2026, 8, 23, 12, 1),
      );
      expect(committed.uploadStatus, SegmentUploadStatus.uploaded);
      expect(committed.acknowledgedUploadGeneration, 3);
    });

    test('an idle segment round-trips unchanged', () {
      final segment = RecordingSegment.fromJson(
        _json(next: 3, active: 0, acknowledged: 2, status: 'uploaded'),
      );
      expect(segment.activeUploadGeneration, 0);
      expect(segment.acknowledgedUploadGeneration, 2);
      expect(segment.nextUploadGeneration, 3);
    });
  });
}
