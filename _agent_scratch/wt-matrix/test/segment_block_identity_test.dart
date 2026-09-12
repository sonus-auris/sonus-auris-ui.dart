import 'dart:io';

import 'package:audio_dashcam/src/models/recording_segment.dart';
import 'package:audio_dashcam/src/models/segment_block_identity.dart';
import 'package:audio_dashcam/src/services/segment_index.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const firstUuid = '0198a68f-1111-7abc-8def-0123456789ab';
  const secondUuid = '0198a68f-1111-7abc-8def-0123456789ac';
  final instant = DateTime.utc(2026, 8, 14, 12, 34, 56, 789);

  test('same-millisecond parallel blocks remain unique and meaningful', () {
    final first = SegmentBlockIdentity.create(
      startedAtUtc: instant,
      deviceId: 'raw-private-install-id',
      captureSessionId: 'capture-session-a',
      useCase: 'meeting',
      sequence: 42,
      uuidV7: firstUuid,
    );
    final second = SegmentBlockIdentity.create(
      startedAtUtc: instant,
      deviceId: 'raw-private-install-id',
      captureSessionId: 'capture-session-a',
      useCase: 'meeting',
      sequence: 42,
      uuidV7: secondUuid,
    );

    expect(first.id, isNot(second.id));
    expect(first.id, startsWith('20260814t123456789z-mtg-'));
    expect(first.shortId, contains('-q0016'));
    expect(first.id, isNot(contains('raw-private-install-id')));
    expect(first.id, matches(RegExp(r'^[a-z0-9-]+$')));
  });

  test('clock rollback cannot overwrite a prior block', () {
    final laterClock = SegmentBlockIdentity.create(
      startedAtUtc: instant,
      deviceId: 'device-a',
      captureSessionId: 'session-a',
      useCase: 'security',
      sequence: 0,
      uuidV7: firstUuid,
    );
    final rolledBackClock = SegmentBlockIdentity.create(
      startedAtUtc: instant.subtract(const Duration(minutes: 5)),
      deviceId: 'device-a',
      captureSessionId: 'session-a',
      useCase: 'security',
      sequence: 1,
      uuidV7: secondUuid,
    );

    expect(rolledBackClock.id, isNot(laterClock.id));
    expect(rolledBackClock.id, contains('-q0001-'));
  });

  test('segment paths use the supplied immutable block id', () async {
    final temp = await Directory.systemTemp.createTemp('sonus-block-id-test-');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });
    final index = SegmentIndex(baseDirectoryProvider: () async => temp);

    final first = await index.createSegmentPath(
      instant,
      extension: '.wav',
      segmentId: 'block-a-0198a68f11117abc8def0123456789ab',
    );
    final second = await index.createSegmentPath(
      instant,
      extension: '.wav',
      segmentId: 'block-b-0198a68f11117abc8def0123456789ac',
    );

    expect(first, isNot(second));
    expect(first, endsWith('block-a-0198a68f11117abc8def0123456789ab.wav'));
    expect(second, endsWith('block-b-0198a68f11117abc8def0123456789ac.wav'));
  });

  test('handoff lineage survives the crash-recovery JSON index', () {
    final segment = RecordingSegment(
      id: 'block-a',
      startedAtUtc: instant,
      endedAtUtc: instant.add(const Duration(seconds: 60)),
      byteSize: 128,
      uploadStatus: SegmentUploadStatus.pending,
      captureSessionId: 'capture-new',
      blockShortId: 'sec-deadbeef-a1b2c3-q0000',
      blockUuid: firstUuid,
      handoffId: secondUuid,
      handoffFromCaptureSessionId: 'capture-old',
      handoffOverlapMillis: 900,
    );

    final restored = RecordingSegment.fromJson(segment.toJson());
    expect(restored.blockShortId, segment.blockShortId);
    expect(restored.blockUuid, firstUuid);
    expect(restored.handoffId, secondUuid);
    expect(restored.handoffFromCaptureSessionId, 'capture-old');
    expect(restored.handoffOverlapMillis, 900);
  });
}
