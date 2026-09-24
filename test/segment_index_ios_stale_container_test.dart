import 'dart:convert';
import 'dart:io';

import 'package:audio_dashcam/src/models/recording_segment.dart';
import 'package:audio_dashcam/src/services/segment_index.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  late Directory currentStorage;
  late Directory previousStorage;
  late SegmentIndex index;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('sonus-ios-container-test-');
    currentStorage = Directory(p.join(root.path, 'current-container'));
    previousStorage = Directory(p.join(root.path, 'previous-container'));
    await currentStorage.create(recursive: true);
    await previousStorage.create(recursive: true);
    index = SegmentIndex(baseDirectoryProvider: () async => currentStorage);
  });

  tearDown(() async {
    if (await root.exists()) {
      await root.delete(recursive: true);
    }
  });

  test('stale iOS container path cannot abort retention during startup', () async {
    final cutoff = DateTime.utc(2026, 9, 24, 12);
    final outside = await _writeOldContainerAudio(
      previousStorage,
      'stale-pending.m4a',
    );
    final segment = _segment(
      id: 'stale-pending',
      localPath: outside.path,
      endedAtUtc: cutoff.subtract(const Duration(hours: 1)),
      uploadStatus: SegmentUploadStatus.pending,
    );
    await index.saveSegments([segment]);

    final result = await index.enforceDeviceRetention(
      segments: await index.loadSegments(),
      cutoffUtc: cutoff,
    );

    expect(await outside.exists(), isTrue);
    expect(result.single.localPath, isNull);
    expect(result.single.uploadStatus, SegmentUploadStatus.failed);
    expect(
      result.single.error,
      startsWith(SegmentIndex.retentionExpiredErrorPrefix),
    );

    final restarted = await index.loadSegments();
    expect(restarted.single.localPath, isNull);
    expect(await outside.exists(), isTrue);
  });

  test('stale iOS container tombstone is reconciled without deleting outside', () async {
    final cutoff = DateTime.utc(2026, 9, 24, 12);
    final outside = await _writeOldContainerAudio(
      previousStorage,
      'stale-tombstone.m4a',
    );
    final segment = _segment(
      id: 'stale-tombstone',
      localPath: outside.path,
      endedAtUtc: cutoff.subtract(const Duration(hours: 2)),
      uploadStatus: SegmentUploadStatus.pending,
    );
    await index.saveSegments([segment]);

    final tombstone = File(
      p.join(currentStorage.path, SegmentIndex.retentionTombstoneFileName),
    );
    await tombstone.writeAsString(
      const JsonEncoder.withIndent('  ').convert([
        {
          'version': 1,
          'segmentId': 'stale-tombstone',
          'reason': 'retention',
          'cutoffUtc': '2026-09-24T12:00:00.000Z',
          'expiredBeforeBackup': true,
          'artifactPaths': <String>[],
        },
      ]),
      flush: true,
    );

    // Fill in the real outside path after using a const-friendly structure.
    final decoded = jsonDecode(await tombstone.readAsString()) as List<dynamic>;
    (decoded.single as Map<String, dynamic>)['artifactPaths'] = [outside.path];
    await tombstone.writeAsString(
      const JsonEncoder.withIndent('  ').convert(decoded),
      flush: true,
    );

    final recovered = await index.loadSegments();

    expect(await outside.exists(), isTrue);
    expect(recovered.single.localPath, isNull);
    expect(recovered.single.uploadStatus, SegmentUploadStatus.failed);
    expect(await tombstone.exists(), isFalse);
  });

  test('free-space cleanup forgets stale uploaded path without touching it', () async {
    final outside = await _writeOldContainerAudio(
      previousStorage,
      'stale-uploaded.m4a',
    );
    final segment = _segment(
      id: 'stale-uploaded',
      localPath: outside.path,
      endedAtUtc: DateTime.utc(2026, 9, 24, 9),
      uploadStatus: SegmentUploadStatus.uploaded,
      remoteKey: 'ciphertext/stale-uploaded.sac',
    );

    final result = await index.enforceFreeSpaceFloor(
      segments: [segment],
      minFreeBytes: 1,
      freeBytes: (_) async => 0,
    );

    expect(await outside.exists(), isTrue);
    expect(result.single.localPath, isNull);
    expect(result.single.uploadStatus, SegmentUploadStatus.uploaded);
    expect(result.single.remoteKey, 'ciphertext/stale-uploaded.sac');
  });
}

Future<File> _writeOldContainerAudio(Directory base, String name) async {
  final segments = Directory(p.join(base.path, 'segments'));
  await segments.create(recursive: true);
  final file = File(p.join(segments.path, name));
  await file.writeAsBytes(List<int>.filled(64, 1), flush: true);
  return file;
}

RecordingSegment _segment({
  required String id,
  required String localPath,
  required DateTime endedAtUtc,
  required SegmentUploadStatus uploadStatus,
  String? remoteKey,
}) {
  return RecordingSegment(
    id: id,
    startedAtUtc: endedAtUtc.subtract(const Duration(minutes: 1)),
    endedAtUtc: endedAtUtc,
    localPath: localPath,
    byteSize: 64,
    uploadStatus: uploadStatus,
    remoteKey: remoteKey,
  );
}
