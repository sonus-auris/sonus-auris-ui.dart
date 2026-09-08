import 'dart:collection';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'audio_search_indexer.dart';

const String _protocol = 'sonus.audio-search';
const int _protocolVersion = 1;
const Set<String> _forbiddenCloudFieldNames = <String>{
  'account_id',
  'user_id',
  'owner_id',
  'tenant_id',
  'access_key',
  'access_key_id',
  'secret_access_key',
  'session_token',
  'credential',
  'credentials',
  'presigned_url',
  'signed_url',
  'bearer_url',
  'decryption_key',
  'raw_audio',
  'plaintext_audio',
  'audio_bytes',
  'payload',
};
final RegExp _uuidPattern = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  caseSensitive: false,
);
final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');

/// Creates the complete public `AudioSearchArtifactBatch` wire contract from
/// one locally generated index.
///
/// [OnDeviceAudioSearchIndex.toCloudDerivedPayload] is an internal projection
/// used by older callers; it is intentionally not treated as a complete public
/// protocol message. New sync/upload code must use this builder so batch,
/// recording, generation, revision, consent, fingerprint-parameter, event,
/// landmark, embedding, tombstone, and idempotency coordinates cannot drift.
class AudioSearchArtifactBatchBuilder {
  const AudioSearchArtifactBatchBuilder(this.fingerprintConfig);

  final FourierLandmarkConfig fingerprintConfig;

  /// Returns `null` for [AudioSearchUploadMode.localOnly]. Cloud-bound modes
  /// produce a complete, owner-free protocol message.
  ///
  /// [createdAt] is the immutable artifact-batch creation instant and must be
  /// preserved across retries. Transport attempt time belongs in the sync
  /// envelope, not this payload. [batchId] may change for a retried operation;
  /// it is therefore excluded from the semantic idempotency digest.
  Map<String, Object?>? build({
    required OnDeviceAudioSearchIndex index,
    required AudioSearchUploadMode uploadMode,
    required String batchId,
    required int durationMs,
    required DateTime createdAt,
    String? consentReceiptId,
    List<Map<String, Object?>> audioObjects = const <Map<String, Object?>>[],
    List<Map<String, Object?>> embeddings = const <Map<String, Object?>>[],
    List<Map<String, Object?>> tombstones = const <Map<String, Object?>>[],
  }) {
    fingerprintConfig.validate();
    if (uploadMode == AudioSearchUploadMode.localOnly) {
      if (consentReceiptId != null ||
          audioObjects.isNotEmpty ||
          embeddings.isNotEmpty ||
          tombstones.isNotEmpty) {
        throw ArgumentError(
          'local-only indexing cannot construct or imply a cloud payload',
        );
      }
      return null;
    }

    _requireUuid(batchId, 'batchId');
    _requireUuid(index.recordingId, 'index.recordingId');
    _requireUuid(consentReceiptId ?? '', 'consentReceiptId');
    if (durationMs < 1 || durationMs > 86400000) {
      throw ArgumentError.value(durationMs, 'durationMs');
    }
    final createdAtText = _canonicalUtc(createdAt, 'createdAt');
    if (audioObjects.length > 4 ||
        embeddings.length > 4096 ||
        tombstones.length > 4096) {
      throw ArgumentError('artifact collection limit exceeded');
    }
    if (uploadMode == AudioSearchUploadMode.derivedSearch &&
        audioObjects.isNotEmpty) {
      throw ArgumentError(
        'derived-search batches cannot contain encrypted audio objects',
      );
    }
    if (uploadMode == AudioSearchUploadMode.rawAndDerived &&
        audioObjects.isEmpty) {
      throw ArgumentError(
        'raw-and-derived batches require an encrypted audio object',
      );
    }

    final eventLayers = index.descriptions.map((document) {
      _requireUuid(document.eventId, 'description.eventId');
      _requireUuid(document.recordingId, 'description.recordingId');
      if (document.overlapGroupId != null) {
        _requireUuid(
          document.overlapGroupId!,
          'description.overlapGroupId',
        );
      }
      if (document.endOffsetMs > durationMs) {
        throw ArgumentError(
          'description interval exceeds the recording duration',
        );
      }
      final retention = _canonicalUtc(
        document.retentionExpiresAt,
        'description.retentionExpiresAt',
      );
      if (!document.retentionExpiresAt.isAfter(createdAt)) {
        throw ArgumentError(
          'description retention must be later than artifact creation',
        );
      }
      final event = Map<String, Object?>.of(
        document.toJson(
          privacyScope: 'cloud_search',
          provenance: 'on_device',
          consentReceiptId: consentReceiptId,
        ),
      );
      // `search_terms` is a local/SQL projection, not a public v1 wire field.
      event.remove('search_terms');
      event['retention_expires_at'] = retention;
      event['created_at'] = createdAtText;
      return event;
    }).toList(growable: false);

    final landmarkIds = <String>{};
    final landmarks = index.landmarks.map((landmark) {
      if (landmark.extractorRevision !=
              fingerprintConfig.extractorRevision ||
          landmark.parameterDigest != fingerprintConfig.parameterDigest) {
        throw ArgumentError(
          'landmark parameters do not match the batch fingerprint algorithm',
        );
      }
      if (landmark.anchorOffsetMs + landmark.deltaTimeMs > durationMs) {
        throw ArgumentError('landmark target exceeds recording duration');
      }
      final landmarkId = _deterministicUuid(<Object>[
        index.recordingId,
        index.indexGeneration,
        index.sourceRevision,
        landmark.hashHex,
        landmark.anchorOffsetMs,
        landmark.anchorFrequencyBin,
        landmark.targetFrequencyBin,
        landmark.deltaTimeMs,
      ].join('|'));
      if (!landmarkIds.add(landmarkId)) {
        throw ArgumentError('duplicate landmark identity');
      }
      return <String, Object?>{
        'landmark_id': landmarkId,
        'recording_id': index.recordingId,
        'fingerprint_version': landmark.extractorRevision,
        'index_generation': index.indexGeneration,
        'source_revision': index.sourceRevision,
        'fingerprint_hash': landmark.hashHex,
        'anchor_offset_ms': landmark.anchorOffsetMs,
        'anchor_frequency_bin': landmark.anchorFrequencyBin,
        'target_frequency_bin': landmark.targetFrequencyBin,
        'delta_time_ms': landmark.deltaTimeMs,
      };
    }).toList(growable: false);

    final payloadWithoutOperationIdentity = <String, Object?>{
      'recording_id': index.recordingId,
      'duration_ms': durationMs,
      'upload_mode': _uploadModeWire(uploadMode),
      'consent_receipt_id': consentReceiptId,
      'index_generation': index.indexGeneration,
      'source_revision': index.sourceRevision,
      'audio_objects': audioObjects,
      'fingerprint_algorithm': <String, Object?>{
        'algorithm_id': 'sonus-landmark',
        'version': fingerprintConfig.extractorRevision,
        'parameters_sha256': fingerprintConfig.parameterDigest,
        'sample_rate_hz': fingerprintConfig.sampleRateHz,
        'window_size_samples': fingerprintConfig.fftSize,
        'hop_size_samples': fingerprintConfig.hopSize,
        'fanout': fingerprintConfig.fanout,
        'min_frequency_hz': fingerprintConfig.minFrequencyHz,
        'max_frequency_hz': fingerprintConfig.maxFrequencyHz,
      },
      'event_layers': eventLayers,
      'landmarks': landmarks,
      'embeddings': embeddings,
      'tombstones': tombstones,
      'created_at': createdAtText,
    };
    final frozenPayload = _deepFreeze(
      payloadWithoutOperationIdentity,
      'artifact_batch',
    ) as Map<String, Object?>;
    final idempotencyKey = sha256
        .convert(
          utf8.encode(jsonEncode(_canonicalize(frozenPayload))),
        )
        .toString();
    if (!_sha256Pattern.hasMatch(idempotencyKey)) {
      throw StateError('idempotency digest is not canonical SHA-256');
    }

    return _deepFreeze(
      <String, Object?>{
        'message_type': 'artifact_batch',
        'protocol': _protocol,
        'protocol_version': _protocolVersion,
        'batch_id': batchId,
        ...frozenPayload,
        'idempotency_key': idempotencyKey,
      },
      'artifact_batch',
    ) as Map<String, Object?>;
  }
}

String _uploadModeWire(AudioSearchUploadMode uploadMode) => switch (uploadMode) {
  AudioSearchUploadMode.localOnly => 'local_only',
  AudioSearchUploadMode.derivedSearch => 'derived_search',
  AudioSearchUploadMode.rawAndDerived => 'raw_and_derived',
};

Object? _deepFreeze(Object? value, String field) {
  if (value is Map) {
    final copy = <String, Object?>{};
    for (final entry in value.entries) {
      if (entry.key is! String) {
        throw ArgumentError('$field maps require string keys');
      }
      final key = entry.key as String;
      if (_forbiddenCloudFieldNames.contains(key.toLowerCase())) {
        throw ArgumentError(
          '$field.$key is forbidden in a client-created audio-search artifact',
        );
      }
      copy[key] = _deepFreeze(entry.value, '$field.$key');
    }
    return Map<String, Object?>.unmodifiable(copy);
  }
  if (value is List) {
    return List<Object?>.unmodifiable(
      value.indexed.map(
        (entry) => _deepFreeze(entry.$2, '$field[${entry.$1}]'),
      ),
    );
  }
  if (value == null || value is String || value is bool || value is int) {
    return value;
  }
  if (value is double && value.isFinite) return value;
  throw ArgumentError('$field contains an unsupported protocol value');
}

Object? _canonicalize(Object? value) {
  if (value is Map) {
    final sorted = SplayTreeMap<String, Object?>();
    for (final entry in value.entries) {
      if (entry.key is! String) {
        throw ArgumentError('canonical payload maps require string keys');
      }
      sorted[entry.key as String] = _canonicalize(entry.value);
    }
    return sorted;
  }
  if (value is List) {
    return value.map(_canonicalize).toList(growable: false);
  }
  if (value == null || value is String || value is bool || value is int) {
    return value;
  }
  if (value is double && value.isFinite) return value;
  throw ArgumentError('canonical payload contains an unsupported value');
}

String _canonicalUtc(DateTime value, String field) {
  if (!value.isUtc || value.microsecond != 0) {
    throw ArgumentError(
      '$field must be UTC with no precision finer than milliseconds',
    );
  }
  return value.toIso8601String();
}

void _requireUuid(String value, String field) {
  if (!_uuidPattern.hasMatch(value)) {
    throw ArgumentError.value(value, field, 'must be a canonical UUID');
  }
}

String _deterministicUuid(String value) {
  final bytes = sha256.convert(utf8.encode(value)).bytes.sublist(0, 16);
  bytes[6] = (bytes[6] & 0x0f) | 0x50;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  String byte(int index) => bytes[index].toRadixString(16).padLeft(2, '0');
  return <String>[
    List<String>.generate(4, (index) => byte(index)).join(),
    List<String>.generate(2, (index) => byte(index + 4)).join(),
    List<String>.generate(2, (index) => byte(index + 6)).join(),
    List<String>.generate(2, (index) => byte(index + 8)).join(),
    List<String>.generate(6, (index) => byte(index + 10)).join(),
  ].join('-');
}
