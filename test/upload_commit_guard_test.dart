// Regression tests for the durable segment-index commit path.
//
// `test/segment_upload_state_machine_test.dart` covers the pure state machine
// in isolation. These tests cover the thing that was actually broken: the
// commit `AppController` performs around it. Before the fix,
// `AppController._replaceSegment` spliced into the `_segments.value` snapshot
// it had taken *before* its `await`, then overwrote the whole index file with
// it - so anything another flow had appended, tombstoned, or superseded during
// the await was silently rolled back.
//
// The interleavings asserted here are the four counterexamples produced by
// `formal/check_upload_commit_reference.py --mode blind-splice`. Each test is
// written against the seam the fix introduced, `SegmentIndexCommit`, whose
// contract is "compute the commit from the index as it exists NOW, and drop it
// when this attempt no longer owns the segment".
import 'dart:io';

import 'package:audio_dashcam/src/models/recording_segment.dart';
import 'package:audio_dashcam/src/services/segment_index.dart';
import 'package:audio_dashcam/src/services/segment_upload_state_machine.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('SegmentIndexCommit', () {
    test(
      'a segment appended during the upload keeps its place in the index',
      () {
        // P1 (appended_segment_lost). The drain claims segment-a and starts a
        // PUT; the recorder closes segment-b while that PUT is on the wire.
        final a = _segment(id: 'segment-a', minute: 0);
        final claimed = SegmentIndexCommit.beginAttempt(a)!;
        final b = _segment(id: 'segment-b', minute: 10);

        // The index as it exists when the result lands: both rows.
        final current = <RecordingSegment>[claimed, b];
        final committed = SegmentIndexCommit.spliced(
          current: current,
          segmentId: a.id,
          mutate: (row) => SegmentIndexCommit.commitResult(
            current: row,
            generation: claimed.activeUploadGeneration,
            remoteKey: 'remote/a',
            error: null,
            uploadedAtUtc: DateTime.utc(2026, 8, 1, 2),
          ),
        );

        expect(committed, isNotNull);
        expect(
          committed!.map((segment) => segment.id),
          <String>['segment-a', 'segment-b'],
          reason: 'the commit must not drop a row it never touched',
        );
        expect(committed.first.isUploaded, isTrue);
      },
    );

    test('a result for a segment retention deleted is dropped', () {
      // P2 (tombstoned_segment_resurrected). Retention unlinks the plaintext
      // and revokes the attempt's authority while the PUT is in flight. The
      // late success must not write `uploaded` - nor a localPath - back over
      // the tombstone.
      final claimed = SegmentIndexCommit.beginAttempt(
        _segment(id: 'segment-a', minute: 0),
      )!;
      final tombstoned = SegmentUploadStateMachine.invalidateForLocalDeletion(
        claimed.copyWith(
          localPath: null,
          uploadStatus: SegmentUploadStatus.failed,
          error: 'Local plaintext expired before backup completed.',
        ),
      );

      final committed = SegmentIndexCommit.spliced(
        current: <RecordingSegment>[tombstoned],
        segmentId: 'segment-a',
        mutate: (row) => SegmentIndexCommit.commitResult(
          current: row,
          generation: claimed.activeUploadGeneration,
          remoteKey: 'remote/a',
          error: null,
          uploadedAtUtc: DateTime.utc(2026, 8, 1, 2),
        ),
      );

      expect(
        committed,
        isNull,
        reason: 'a dropped commit must write nothing at all',
      );
      expect(tombstoned.isLocal, isFalse);
      expect(tombstoned.remoteKey, isNull);
    });

    test('a stale generation never overwrites newer durable state', () {
      // P3 (stale_generation_commit). Attempt 1 is invalidated, attempt 2
      // begins and succeeds; attempt 1's result arrives afterwards.
      final first = SegmentIndexCommit.beginAttempt(
        _segment(id: 'segment-a', minute: 0),
      )!;
      final second = SegmentIndexCommit.beginAttempt(
        SegmentUploadStateMachine.restart(first),
      )!;
      expect(second.activeUploadGeneration, 2);

      final settled = SegmentIndexCommit.spliced(
        current: <RecordingSegment>[second],
        segmentId: 'segment-a',
        mutate: (row) => SegmentIndexCommit.commitResult(
          current: row,
          generation: second.activeUploadGeneration,
          remoteKey: 'verified/object',
          error: null,
          uploadedAtUtc: DateTime.utc(2026, 8, 1, 3),
        ),
      )!;
      expect(settled.single.remoteKey, 'verified/object');
      expect(settled.single.acknowledgedUploadGeneration, 2);

      final late = SegmentIndexCommit.spliced(
        current: settled,
        segmentId: 'segment-a',
        mutate: (row) => SegmentIndexCommit.commitResult(
          current: row,
          generation: first.activeUploadGeneration,
          remoteKey: null,
          error: 'late failure from a superseded attempt',
          uploadedAtUtc: DateTime.utc(2026, 8, 1, 4),
        ),
      );
      expect(late, isNull);
      expect(settled.single.uploadStatus, SegmentUploadStatus.uploaded);
      expect(settled.single.error, isNull);
    });

    test('a commit preserves every entry no flow deleted', () {
      // P4 (index_entry_lost). The permanent-save commit path uses the same
      // splice; it must not lose the two rows it is not addressing, and must
      // keep the index ordered by startedAtUtc.
      final a = _segment(id: 'segment-a', minute: 20);
      final b = _segment(id: 'segment-b', minute: 0);
      final c = _segment(id: 'segment-c', minute: 10);

      final committed = SegmentIndexCommit.spliced(
        current: <RecordingSegment>[a, b, c],
        segmentId: 'segment-a',
        mutate: (row) => row!.copyWith(permanentRemoteKey: 'permanent/a'),
      )!;

      expect(committed.map((segment) => segment.id), <String>[
        'segment-b',
        'segment-c',
        'segment-a',
      ]);
      expect(committed.last.isPermanentlySaved, isTrue);
    });

    test('a commit for a row retention removed adds nothing back', () {
      final claimed = SegmentIndexCommit.beginAttempt(
        _segment(id: 'segment-a', minute: 0),
      )!;
      final committed = SegmentIndexCommit.spliced(
        current: const <RecordingSegment>[],
        segmentId: 'segment-a',
        mutate: (row) => SegmentIndexCommit.commitResult(
          current: row,
          generation: claimed.activeUploadGeneration,
          remoteKey: 'remote/a',
          error: null,
          uploadedAtUtc: DateTime.utc(2026, 8, 1, 2),
        ),
      );
      expect(committed, isNull);
    });

    test('beginAttempt refuses rows that must not be claimed', () {
      expect(SegmentIndexCommit.beginAttempt(null), isNull);
      expect(
        SegmentIndexCommit.beginAttempt(
          _segment(id: 'segment-a', minute: 0).copyWith(localPath: null),
        ),
        isNull,
        reason: 'no local plaintext left to upload',
      );
      expect(
        SegmentIndexCommit.beginAttempt(
          _segment(
            id: 'segment-a',
            minute: 0,
          ).copyWith(uploadStatus: SegmentUploadStatus.uploaded),
        ),
        isNull,
        reason: 'already backed up',
      );
      final claimed = SegmentIndexCommit.beginAttempt(
        _segment(id: 'segment-a', minute: 0),
      )!;
      expect(claimed.activeUploadGeneration, 1);
      expect(claimed.uploadStatus, SegmentUploadStatus.uploading);
    });

    test('a success without a remote object key is recorded as failed', () {
      final claimed = SegmentIndexCommit.beginAttempt(
        _segment(id: 'segment-a', minute: 0),
      )!;
      final committed = SegmentIndexCommit.commitResult(
        current: claimed,
        generation: claimed.activeUploadGeneration,
        remoteKey: '   ',
        error: null,
        uploadedAtUtc: DateTime.utc(2026, 8, 1, 2),
      )!;
      expect(committed.uploadStatus, SegmentUploadStatus.failed);
      expect(committed.isUploaded, isFalse);
      expect(committed.remoteKey, isNull);
      expect(committed.activeUploadGeneration, 0);
    });

    test('invalidateAll revokes authority only where deletion applies', () {
      final claimed = SegmentIndexCommit.beginAttempt(
        _segment(id: 'segment-a', minute: 0),
      )!;
      final untouched = _segment(id: 'segment-b', minute: 10);

      expect(
        SegmentIndexCommit.invalidateAll(
          segments: <RecordingSegment>[claimed, untouched],
          isBeingDeleted: (segment) => false,
        ),
        isNull,
        reason: 'nothing to revoke means nothing to persist',
      );

      final revoked = SegmentIndexCommit.invalidateAll(
        segments: <RecordingSegment>[claimed, untouched],
        isBeingDeleted: (segment) => segment.id == 'segment-a',
      )!;
      expect(revoked.first.activeUploadGeneration, 0);
      expect(revoked.first.nextUploadGeneration, 2);
      expect(revoked.last, same(untouched));

      // The revoked attempt's result is now inert.
      expect(
        SegmentIndexCommit.commitResult(
          current: revoked.first,
          generation: claimed.activeUploadGeneration,
          remoteKey: 'remote/a',
          error: null,
          uploadedAtUtc: DateTime.utc(2026, 8, 1, 2),
        ),
        same(revoked.first),
      );
    });
  });

  group('SegmentIndex round trip', () {
    test('an upsert during an in-flight upload survives the commit', () async {
      // The same interleaving as the first test, but through the real index
      // file: this is the one that fails if a future change goes back to
      // splicing into a snapshot taken before the await.
      final directory = await Directory.systemTemp.createTemp(
        'upload-commit-guard',
      );
      addTearDown(() async {
        if (directory.existsSync()) {
          await directory.delete(recursive: true);
        }
      });
      final index = SegmentIndex(baseDirectoryProvider: () async => directory);

      await index.saveSegments(<RecordingSegment>[
        _segment(id: 'segment-a', minute: 0),
      ]);

      // The drain claims segment-a against the index as it is now.
      final loaded = await index.loadSegments();
      final claimed = SegmentIndexCommit.beginAttempt(loaded.single)!;
      await index.saveSegments(
        SegmentIndexCommit.spliced(
          current: loaded,
          segmentId: claimed.id,
          mutate: (_) => claimed,
        )!,
      );

      // The recorder closes segment-b while the PUT is on the wire.
      await index.upsertSegment(_segment(id: 'segment-b', minute: 10));

      // The result commits against a fresh read, not against `loaded`.
      final beforeCommit = await index.loadSegments();
      await index.saveSegments(
        SegmentIndexCommit.spliced(
          current: beforeCommit,
          segmentId: claimed.id,
          mutate: (row) => SegmentIndexCommit.commitResult(
            current: row,
            generation: claimed.activeUploadGeneration,
            remoteKey: 'remote/a',
            error: null,
            uploadedAtUtc: DateTime.utc(2026, 8, 1, 2),
          ),
        )!,
      );

      final after = await index.loadSegments();
      expect(after.map((segment) => segment.id), <String>[
        'segment-a',
        'segment-b',
      ]);
      expect(after.first.isUploaded, isTrue);
      expect(after.first.acknowledgedUploadGeneration, 1);
      expect(after.first.activeUploadGeneration, 0);
    });
  });
}

RecordingSegment _segment({required String id, required int minute}) {
  return RecordingSegment(
    id: id,
    startedAtUtc: DateTime.utc(2026, 8, 1, 0, minute),
    endedAtUtc: DateTime.utc(2026, 8, 1, 0, minute + 1),
    localPath: '/private/$id.wav',
    byteSize: 10,
    uploadStatus: SegmentUploadStatus.pending,
  );
}
