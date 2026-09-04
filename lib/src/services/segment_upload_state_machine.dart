// Production upload-attempt transitions shared by AppController and formal tests.
import '../models/recording_segment.dart';

/// Deterministic, persistence-safe upload-attempt transitions.
///
/// [RecordingSegment.activeUploadGeneration] identifies the only network result
/// allowed to mutate the segment. Beginning a retry advances the generation;
/// retention deletion or restart invalidates the prior active generation. A late
/// success/failure therefore stutters instead of overwriting newer durable state.
abstract final class SegmentUploadStateMachine {
  static bool canBegin(RecordingSegment segment) {
    return segment.isLocal &&
        (segment.uploadStatus == SegmentUploadStatus.pending ||
            segment.uploadStatus == SegmentUploadStatus.uploading ||
            segment.uploadStatus == SegmentUploadStatus.failed);
  }

  static RecordingSegment begin(RecordingSegment segment) {
    if (!canBegin(segment)) {
      throw StateError(
        'Upload attempts require local plaintext in a retryable state.',
      );
    }
    final generation = _nextGeneration(segment);
    return segment.copyWith(
      uploadStatus: SegmentUploadStatus.uploading,
      nextUploadGeneration: generation + 1,
      activeUploadGeneration: generation,
      error: null,
    );
  }

  static RecordingSegment succeed({
    required RecordingSegment current,
    required int generation,
    required String remoteKey,
    required DateTime uploadedAtUtc,
  }) {
    final key = remoteKey.trim();
    if (generation <= 0) {
      throw ArgumentError.value(generation, 'generation', 'must be positive');
    }
    if (key.isEmpty) {
      throw ArgumentError.value(remoteKey, 'remoteKey', 'must not be empty');
    }
    if (current.activeUploadGeneration != generation) {
      return current;
    }
    return current.copyWith(
      uploadStatus: SegmentUploadStatus.uploaded,
      remoteKey: key,
      uploadedAtUtc: uploadedAtUtc.toUtc(),
      activeUploadGeneration: 0,
      acknowledgedUploadGeneration: generation,
      nextUploadGeneration: _atLeast(
        current.nextUploadGeneration,
        generation + 1,
      ),
      error: null,
    );
  }

  static RecordingSegment fail({
    required RecordingSegment current,
    required int generation,
    required String? error,
  }) {
    if (generation <= 0) {
      throw ArgumentError.value(generation, 'generation', 'must be positive');
    }
    if (current.activeUploadGeneration != generation) {
      return current;
    }
    return current.copyWith(
      uploadStatus: SegmentUploadStatus.failed,
      activeUploadGeneration: 0,
      nextUploadGeneration: _atLeast(
        current.nextUploadGeneration,
        generation + 1,
      ),
      error: error,
    );
  }

  /// Invalidates any in-flight result before local deletion becomes durable.
  static RecordingSegment invalidateForLocalDeletion(RecordingSegment segment) {
    final invalidatedGeneration = segment.activeUploadGeneration;
    return segment.copyWith(
      activeUploadGeneration: 0,
      nextUploadGeneration: invalidatedGeneration <= 0
          ? _atLeast(segment.nextUploadGeneration, 1)
          : _atLeast(segment.nextUploadGeneration, invalidatedGeneration + 1),
    );
  }

  /// Clears process-owned attempt state while preserving the persisted status.
  static RecordingSegment restart(RecordingSegment segment) {
    return invalidateForLocalDeletion(segment);
  }

  /// Stable abstract projection used by refinement tests and future ITF replay.
  static Map<String, Object?> project(RecordingSegment segment) {
    return <String, Object?>{
      'status': segment.uploadStatus.name,
      'isLocal': segment.isLocal,
      'hasVerifiedRemote': segment.isUploaded,
      'nextGeneration': segment.nextUploadGeneration,
      'activeGeneration': segment.activeUploadGeneration,
      'acknowledgedGeneration': segment.acknowledgedUploadGeneration,
    };
  }

  static int _nextGeneration(RecordingSegment segment) {
    var generation = _atLeast(segment.nextUploadGeneration, 1);
    generation = _atLeast(generation, segment.activeUploadGeneration + 1);
    generation = _atLeast(generation, segment.acknowledgedUploadGeneration + 1);
    return generation;
  }

  static int _atLeast(int value, int minimum) {
    return value < minimum ? minimum : value;
  }
}


/// Commit rules for the durable segment index, shared by [AppController] and
/// its tests.
///
/// A durable read-modify-write of the index has two halves. The serialised
/// critical section needs an event loop and a file, so it stays in
/// `AppController._commitSegmentMutation`. Deciding what the index should
/// become, *given the index as it exists now*, is pure - and it lives here so
/// a regression of the interleaving can be caught without an event loop.
///
/// The rule these functions enforce is the one the drain used to lack: a
/// commit is computed from the list that was just re-read, never from a list
/// snapshotted before an `await`, and a result whose generation is no longer
/// the active one is dropped instead of written.
abstract final class SegmentIndexCommit {
  /// Applies [mutate] to the entry for [segmentId] within [current].
  ///
  /// [current] must be the list just read from the index, not a snapshot held
  /// across an await. Returns the list to persist, or null when the commit is
  /// dropped and nothing should be written - which is what happens when
  /// [mutate] returns null, or returns the row it was given unchanged (how
  /// [SegmentUploadStateMachine.succeed] and [SegmentUploadStateMachine.fail]
  /// report a stale generation).
  static List<RecordingSegment>? spliced({
    required List<RecordingSegment> current,
    required String segmentId,
    required RecordingSegment? Function(RecordingSegment? current) mutate,
  }) {
    final segments = [...current];
    final index = segments.indexWhere((item) => item.id == segmentId);
    final existing = index == -1 ? null : segments[index];
    final next = mutate(existing);
    if (next == null) {
      return null;
    }
    if (existing != null && identical(next, existing)) {
      return null;
    }
    if (index == -1) {
      segments.add(next);
    } else {
      segments[index] = next;
    }
    segments.sort((a, b) => a.startedAtUtc.compareTo(b.startedAtUtc));
    return segments;
  }

  /// Claims [current] for a new upload attempt.
  ///
  /// Null means the attempt must not start: retention removed the row while it
  /// sat in the drain queue, or it is no longer in a retryable state.
  static RecordingSegment? beginAttempt(RecordingSegment? current) {
    if (current == null || !SegmentUploadStateMachine.canBegin(current)) {
      return null;
    }
    return SegmentUploadStateMachine.begin(current);
  }

  /// Commits one upload result against the row as it is now.
  ///
  /// Returns [current] unchanged when [generation] is no longer the active
  /// one, which [spliced] turns into a dropped commit. A success that carries
  /// no remote object key is recorded as a failure: an empty key is not a
  /// verified remote copy, and must never satisfy a retention backup check.
  static RecordingSegment? commitResult({
    required RecordingSegment? current,
    required int generation,
    required String? remoteKey,
    required String? error,
    required DateTime uploadedAtUtc,
  }) {
    if (current == null) {
      return null;
    }
    final key = remoteKey?.trim() ?? '';
    if (key.isNotEmpty) {
      return SegmentUploadStateMachine.succeed(
        current: current,
        generation: generation,
        remoteKey: key,
        uploadedAtUtc: uploadedAtUtc,
      );
    }
    return SegmentUploadStateMachine.fail(
      current: current,
      generation: generation,
      error: error ?? 'Upload completed without a remote object key.',
    );
  }

  /// Revokes upload authority for every row whose local plaintext is about to
  /// be, or has already been, deleted. Returns null when nothing changed.
  static List<RecordingSegment>? invalidateAll({
    required List<RecordingSegment> segments,
    required bool Function(RecordingSegment segment) isBeingDeleted,
  }) {
    final updated = <RecordingSegment>[];
    var changed = false;
    for (final segment in segments) {
      if (segment.activeUploadGeneration > 0 && isBeingDeleted(segment)) {
        updated.add(
          SegmentUploadStateMachine.invalidateForLocalDeletion(segment),
        );
        changed = true;
      } else {
        updated.add(segment);
      }
    }
    return changed ? updated : null;
  }
}
