// Secure on-device voice-profile enrollment and MFCC speaker matching.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../settings_store.dart';
import 'voice_fingerprinter.dart';

/// One enrolled speaker profile. Only the derived MFCC fingerprint is retained;
/// enrollment audio is discarded as soon as the fingerprint is computed.
class VoiceProfileSample {
  const VoiceProfileSample({
    required this.id,
    required this.createdAtUtc,
    required this.fingerprint,
    required this.label,
    required this.colorValue,
  });

  final String id;
  final DateTime createdAtUtc;
  final List<double> fingerprint;
  final String label;
  final int colorValue;

  Map<String, dynamic> toJson() => {
    'id': id,
    'createdAtUtc': createdAtUtc.toIso8601String(),
    'fingerprint': fingerprint,
    'label': label,
    'colorValue': colorValue,
  };

  VoiceProfileSample copyWith({String? label, int? colorValue}) =>
      VoiceProfileSample(
        id: id,
        createdAtUtc: createdAtUtc,
        fingerprint: fingerprint,
        label: label ?? this.label,
        colorValue: colorValue ?? this.colorValue,
      );

  static VoiceProfileSample? fromJson(
    Map<String, dynamic> json, {
    required int fallbackColor,
  }) {
    final id = json['id'];
    final createdAt = DateTime.tryParse(json['createdAtUtc'] as String? ?? '');
    final rawFingerprint = json['fingerprint'];
    if (id is! String || createdAt == null || rawFingerprint is! List) {
      return null;
    }
    final fingerprint = <double>[];
    for (final value in rawFingerprint) {
      if (value is! num) {
        return null;
      }
      fingerprint.add(value.toDouble());
    }
    final rawLabel = (json['label'] as String? ?? '').trim();
    return VoiceProfileSample(
      id: id,
      createdAtUtc: createdAt.toUtc(),
      fingerprint: fingerprint,
      label: rawLabel.isEmpty ? 'My voice' : rawLabel,
      colorValue: (json['colorValue'] as num?)?.toInt() ?? fallbackColor,
    );
  }
}

/// Result of matching live audio against an enrolled voice.
class VoiceMatch {
  const VoiceMatch({
    required this.similarity,
    required this.isMatch,
    this.sampleId,
    this.label,
    this.colorValue,
  });

  final double similarity;
  final bool isMatch;
  final String? sampleId;
  final String? label;
  final int? colorValue;
}

/// Owns up to five named, color-coded speaker profiles.
///
/// Production persistence uses Android Keystore / Apple Keychain through
/// [SecretValueStore]. The legacy plaintext index and enrollment WAVs are
/// migrated once and then deleted. No raw enrollment audio is retained or
/// uploaded.
class VoiceProfileService {
  VoiceProfileService({
    VoiceFingerprinter? fingerprinter,
    SecretValueStore? secretValueStore,
    Future<Directory> Function()? legacyBaseDirectoryProvider,
  }) : fingerprinter = fingerprinter ?? VoiceFingerprinter(),
       _secretStore = secretValueStore ?? _defaultSecretStore,
       _legacyBaseDirectoryProvider =
           legacyBaseDirectoryProvider ?? getApplicationSupportDirectory;

  static const int maxSamples = 5;
  static const double matchThreshold = 0.82;
  static const String _secureIndexKey =
      'audio_dashcam.voice_profiles.secure.v2';
  static const String _legacyIndexFileName = 'voice_profiles.v1.json';

  static const List<int> profileColors = [
    0xFF147D64,
    0xFFDE6B1F,
    0xFF3D6FB4,
    0xFF8A4FB5,
    0xFFB64059,
  ];

  static const SecretValueStore _defaultSecretStore = FlutterSecretValueStore(
    FlutterSecureStorage(
      aOptions: AndroidOptions(resetOnError: true),
      iOptions: IOSOptions(
        accessibility: KeychainAccessibility.unlocked_this_device,
        synchronizable: false,
      ),
    ),
  );

  final VoiceFingerprinter fingerprinter;
  final SecretValueStore _secretStore;
  final Future<Directory> Function() _legacyBaseDirectoryProvider;

  List<VoiceProfileSample> _samples = const [];
  bool _loaded = false;

  List<VoiceProfileSample> get samples => List.unmodifiable(_samples);
  bool get hasSamples => _samples.isNotEmpty;

  static int colorForPosition(int position) =>
      profileColors[position.abs() % profileColors.length];

  Future<List<VoiceProfileSample>> load() async {
    if (_loaded) {
      return samples;
    }
    final raw = await _secretStore.read(key: _secureIndexKey);
    if (raw != null && raw.trim().isNotEmpty) {
      _samples = _decode(raw);
      _loaded = true;
      return samples;
    }
    _samples = await _migrateLegacyProfiles();
    _loaded = true;
    return samples;
  }

  List<VoiceProfileSample> _decode(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        return const [];
      }
      final loaded = <VoiceProfileSample>[];
      for (final item in decoded.whereType<Map>()) {
        final sample = VoiceProfileSample.fromJson(
          item.cast<String, dynamic>(),
          fallbackColor: colorForPosition(loaded.length),
        );
        if (sample != null) {
          loaded.add(sample);
        }
      }
      return loaded.take(maxSamples).toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  Future<List<VoiceProfileSample>> _migrateLegacyProfiles() async {
    try {
      final base = await _legacyBaseDirectoryProvider();
      final index = File(p.join(base.path, _legacyIndexFileName));
      if (!await index.exists()) {
        return const [];
      }
      final raw = await index.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        return const [];
      }
      final migrated = _decode(raw);
      await _secretStore.write(
        key: _secureIndexKey,
        value: jsonEncode(migrated.map((sample) => sample.toJson()).toList()),
      );
      for (final item in decoded.whereType<Map>()) {
        final wavPath = item['wavPath'];
        if (wavPath is String && wavPath.trim().isNotEmpty) {
          final wav = File(wavPath);
          if (await wav.exists()) {
            await wav.delete();
          }
        }
      }
      await index.delete();
      final clips = Directory(p.join(base.path, 'voice_profiles'));
      if (await clips.exists() && await clips.list().isEmpty) {
        await clips.delete();
      }
      return migrated;
    } catch (_) {
      // A malformed or inaccessible legacy profile must not break app startup.
      return const [];
    }
  }

  Future<void> _save() async {
    if (_samples.isEmpty) {
      await _secretStore.delete(key: _secureIndexKey);
      return;
    }
    await _secretStore.write(
      key: _secureIndexKey,
      value: jsonEncode(_samples.map((sample) => sample.toJson()).toList()),
    );
  }

  Future<({VoiceProfileSample? sample, String? error})> enroll({
    required Float64List mono,
    required int sampleRate,
    String? label,
    int? colorValue,
  }) async {
    await load();
    if (_samples.length >= maxSamples) {
      return (
        sample: null,
        error:
            'You already have $maxSamples enrolled voices. Remove one before adding another.',
      );
    }
    final resampled = VoiceFingerprinter.downsample(
      mono,
      sampleRate,
      fingerprinter.sampleRate,
    );
    final fingerprint = fingerprinter.fingerprint(resampled);
    if (fingerprint == null) {
      return (
        sample: null,
        error:
            'That clip did not contain enough clear speech — try again while speaking normally.',
      );
    }
    final id = DateTime.now().toUtc().microsecondsSinceEpoch.toString();
    final normalizedLabel = _normalizeLabel(
      label,
      fallback: _samples.isEmpty ? 'My voice' : 'Voice ${_samples.length + 1}',
    );
    final sample = VoiceProfileSample(
      id: id,
      createdAtUtc: DateTime.now().toUtc(),
      fingerprint: fingerprint,
      label: normalizedLabel,
      colorValue: colorValue ?? colorForPosition(_samples.length),
    );
    _samples = [..._samples, sample];
    await _save();
    return (sample: sample, error: null);
  }

  Future<void> renameSample(String id, String label) async {
    await load();
    final index = _samples.indexWhere((sample) => sample.id == id);
    if (index < 0) {
      return;
    }
    final next = [..._samples];
    next[index] = next[index].copyWith(
      label: _normalizeLabel(label, fallback: next[index].label),
    );
    _samples = next;
    await _save();
  }

  Future<void> updateColor(String id, int colorValue) async {
    await load();
    final index = _samples.indexWhere((sample) => sample.id == id);
    if (index < 0) {
      return;
    }
    final next = [..._samples];
    next[index] = next[index].copyWith(colorValue: colorValue);
    _samples = next;
    await _save();
  }

  Future<void> removeSample(String id) async {
    await load();
    _samples = _samples.where((sample) => sample.id != id).toList();
    await _save();
  }

  Future<void> clear() async {
    await load();
    _samples = const [];
    await _save();
  }

  /// Matches a clip against every profile, or against [targetSampleId] only.
  Future<VoiceMatch?> match({
    required Float64List mono,
    required int sampleRate,
    String? targetSampleId,
  }) async {
    await load();
    final candidates = targetSampleId == null
        ? _samples
        : _samples.where((sample) => sample.id == targetSampleId).toList();
    if (candidates.isEmpty) {
      return null;
    }
    final resampled = VoiceFingerprinter.downsample(
      mono,
      sampleRate,
      fingerprinter.sampleRate,
    );
    final fingerprint = fingerprinter.fingerprint(resampled);
    if (fingerprint == null) {
      return null;
    }
    var best = -1.0;
    VoiceProfileSample? bestSample;
    for (final sample in candidates) {
      final similarity = VoiceFingerprinter.cosineSimilarity(
        fingerprint,
        sample.fingerprint,
      );
      if (similarity > best) {
        best = similarity;
        bestSample = sample;
      }
    }
    return VoiceMatch(
      similarity: best,
      isMatch: best >= matchThreshold,
      sampleId: bestSample?.id,
      label: bestSample?.label,
      colorValue: bestSample?.colorValue,
    );
  }

  static String _normalizeLabel(String? value, {required String fallback}) {
    final collapsed = (value ?? '').trim().replaceAll(RegExp(r'\s+'), ' ');
    if (collapsed.isEmpty) {
      return fallback;
    }
    return collapsed.length <= 40 ? collapsed : collapsed.substring(0, 40);
  }
}
