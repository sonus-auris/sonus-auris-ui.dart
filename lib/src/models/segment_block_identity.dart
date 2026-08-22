import 'dart:convert';

import 'package:crypto/crypto.dart';

/// A globally unique, filesystem-safe identity for one immutable audio block.
///
/// The readable prefix supports incident lookup without exposing a raw account
/// or device identifier. The complete UUIDv7 suffix provides uniqueness when
/// two recorders open blocks in the same millisecond or the wall clock moves
/// backwards.
class SegmentBlockIdentity {
  const SegmentBlockIdentity({
    required this.id,
    required this.shortId,
    required this.uuidV7,
  });

  final String id;
  final String shortId;
  final String uuidV7;

  static SegmentBlockIdentity create({
    required DateTime startedAtUtc,
    required String deviceId,
    required String captureSessionId,
    required String useCase,
    required int sequence,
    required String uuidV7,
  }) {
    final utc = startedAtUtc.toUtc();
    final timestamp =
        '${utc.year.toString().padLeft(4, '0')}'
        '${utc.month.toString().padLeft(2, '0')}'
        '${utc.day.toString().padLeft(2, '0')}'
        't${utc.hour.toString().padLeft(2, '0')}'
        '${utc.minute.toString().padLeft(2, '0')}'
        '${utc.second.toString().padLeft(2, '0')}'
        '${utc.millisecond.toString().padLeft(3, '0')}z';
    final mode = _mode(useCase);
    final deviceShard = _shard(deviceId, 8);
    final sessionShard = _shard(captureSessionId, 6);
    final sequencePart = sequence.toRadixString(36).padLeft(4, '0');
    final compactUuid = uuidV7.toLowerCase().replaceAll('-', '');
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(compactUuid)) {
      throw const FormatException('Segment UUID must be a canonical UUID.');
    }
    final shortId = '$mode-$deviceShard-$sessionShard-q$sequencePart';
    return SegmentBlockIdentity(
      id: '$timestamp-$shortId-u$compactUuid',
      shortId: shortId,
      uuidV7: uuidV7.toLowerCase(),
    );
  }

  static String _shard(String value, int length) {
    final normalized = value.trim().isEmpty ? 'unassigned' : value.trim();
    return sha256
        .convert(utf8.encode(normalized))
        .toString()
        .substring(0, length);
  }

  static String _mode(String useCase) {
    switch (useCase.trim().toLowerCase()) {
      case 'music':
        return 'mus';
      case 'meeting':
        return 'mtg';
      case 'voice_note':
        return 'vnt';
      case 'ambient':
        return 'amb';
      default:
        return 'sec';
    }
  }
}
