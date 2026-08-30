// Replay-resistant local app unlock using a spoken passphrase + enrolled voice.
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../acoustic/spectral_features.dart';
import '../on_device_speech_client.dart';
import '../settings_store.dart';
import 'voice_profile_service.dart';

class VoiceUnlockSnapshot {
  const VoiceUnlockSnapshot({
    this.enabled = false,
    this.locked = false,
    this.busy = false,
    this.challenge = '',
    this.message,
    this.failedAttempts = 0,
    this.retryAtUtc,
    this.accountRecoveryPending = false,
  });

  final bool enabled;
  final bool locked;
  final bool busy;
  final String challenge;
  final String? message;
  final int failedAttempts;
  final DateTime? retryAtUtc;
  final bool accountRecoveryPending;

  VoiceUnlockSnapshot copyWith({
    bool? enabled,
    bool? locked,
    bool? busy,
    String? challenge,
    Object? message = _unset,
    int? failedAttempts,
    Object? retryAtUtc = _unset,
    bool? accountRecoveryPending,
  }) => VoiceUnlockSnapshot(
    enabled: enabled ?? this.enabled,
    locked: locked ?? this.locked,
    busy: busy ?? this.busy,
    challenge: challenge ?? this.challenge,
    message: identical(message, _unset) ? this.message : message as String?,
    failedAttempts: failedAttempts ?? this.failedAttempts,
    retryAtUtc: identical(retryAtUtc, _unset)
        ? this.retryAtUtc
        : retryAtUtc as DateTime?,
    accountRecoveryPending:
        accountRecoveryPending ?? this.accountRecoveryPending,
  );

  static const Object _unset = Object();
}

class VoiceUnlockService {
  VoiceUnlockService({
    required this.voiceProfiles,
    required this.speechClient,
    SecretValueStore? secretValueStore,
    Random? random,
  }) : _secretStore = secretValueStore ?? _defaultSecretStore,
       _random = random ?? Random.secure();

  static const SecretValueStore _defaultSecretStore = FlutterSecretValueStore(
    FlutterSecureStorage(
      aOptions: AndroidOptions(resetOnError: true),
      iOptions: IOSOptions(
        accessibility: KeychainAccessibility.unlocked_this_device,
        synchronizable: false,
      ),
    ),
  );

  static const String _keyKey = 'audio_dashcam.voice_unlock.hmac_key.v1';
  static const String _verifierKey = 'audio_dashcam.voice_unlock.verifier.v1';
  static const String _profileIdKey =
      'audio_dashcam.voice_unlock.profile_id.v1';
  static const String _recoveryPendingKey =
      'audio_dashcam.voice_unlock.recovery_pending.v1';

  static const List<String> _challengeWords = [
    'amber',
    'cedar',
    'harbor',
    'lantern',
    'meadow',
    'orbit',
    'river',
    'silver',
    'velvet',
    'willow',
  ];

  final VoiceProfileService voiceProfiles;
  final OnDeviceSpeechClient speechClient;
  final SecretValueStore _secretStore;
  final Random _random;
  final ValueNotifier<VoiceUnlockSnapshot> state = ValueNotifier(
    const VoiceUnlockSnapshot(),
  );

  Uint8List? _hmacKey;
  Uint8List? _verifier;
  String? _profileId;

  Future<void> initialize() async {
    final rawKey = await _secretStore.read(key: _keyKey);
    final rawVerifier = await _secretStore.read(key: _verifierKey);
    final profileId = await _secretStore.read(key: _profileIdKey);
    final recoveryPending =
        await _secretStore.read(key: _recoveryPendingKey) == 'true';
    try {
      _hmacKey = rawKey == null ? null : base64Decode(rawKey);
      _verifier = rawVerifier == null ? null : base64Decode(rawVerifier);
      _profileId = profileId?.trim();
    } catch (_) {
      _hmacKey = null;
      _verifier = null;
      _profileId = null;
    }
    final enabled =
        _hmacKey?.length == 32 &&
        _verifier?.isNotEmpty == true &&
        _profileId?.isNotEmpty == true;
    state.value = VoiceUnlockSnapshot(
      enabled: enabled,
      locked: enabled,
      challenge: enabled ? _newChallenge() : '',
      accountRecoveryPending: recoveryPending && enabled,
    );
  }

  void lock() {
    final current = state.value;
    if (!current.enabled || current.locked) {
      return;
    }
    state.value = current.copyWith(
      locked: true,
      challenge: _newChallenge(),
      message: null,
    );
  }

  Future<String> enroll({
    required String passphrase,
    required Uint8List pcm16,
    required int sampleRate,
    required int channels,
    required String voiceLabel,
  }) async {
    final normalizedPassphrase = normalizeSpeech(passphrase);
    final validation = validatePassphrase(normalizedPassphrase);
    if (validation != null) {
      return validation;
    }
    if (!await speechClient.isAvailable()) {
      return 'No offline speech model is available. Install the device language model and try again.';
    }
    final transcript = await speechClient.transcribeDetailed(
      pcm16: pcm16,
      sampleRate: sampleRate,
      channels: channels,
    );
    if (!transcript.isSuccess) {
      return transcript.error ??
          'The spoken passphrase could not be recognized.';
    }
    if (normalizeSpeech(transcript.text!) != normalizedPassphrase) {
      return 'The recognized words did not exactly match the passphrase you entered. Recognized: “${transcript.text}”.';
    }
    final enrollment = await voiceProfiles.enroll(
      mono: pcm16BytesToMonoDoubles(pcm16, channels),
      sampleRate: sampleRate,
      label: voiceLabel,
    );
    if (enrollment.sample == null) {
      return enrollment.error ?? 'The speaker profile could not be created.';
    }
    final hmacKey = Uint8List.fromList(
      List<int>.generate(32, (_) => _random.nextInt(256)),
    );
    final verifier = _digest(hmacKey, normalizedPassphrase);
    try {
      await _secretStore.write(key: _keyKey, value: base64Encode(hmacKey));
      await _secretStore.write(
        key: _verifierKey,
        value: base64Encode(verifier),
      );
      await _secretStore.write(
        key: _profileIdKey,
        value: enrollment.sample!.id,
      );
    } catch (_) {
      await voiceProfiles.removeSample(enrollment.sample!.id);
      return 'The device secure store could not save voice unlock. Nothing was enabled.';
    }
    _hmacKey = hmacKey;
    _verifier = verifier;
    _profileId = enrollment.sample!.id;
    state.value = VoiceUnlockSnapshot(
      enabled: true,
      locked: false,
      challenge: _newChallenge(),
      message:
          'Voice unlock enrolled. It will lock when Sonus Auris leaves the foreground.',
    );
    return state.value.message!;
  }

  Future<String> verify({
    required Uint8List pcm16,
    required int sampleRate,
    required int channels,
  }) async {
    final current = state.value;
    if (!current.enabled) {
      return 'Voice unlock is not enrolled.';
    }
    if (!current.locked) {
      return 'Sonus Auris is already unlocked.';
    }
    final now = DateTime.now().toUtc();
    final retryAt = current.retryAtUtc;
    if (retryAt != null && now.isBefore(retryAt)) {
      final seconds = retryAt.difference(now).inSeconds + 1;
      return 'Too many failed voice attempts. Try again in $seconds seconds.';
    }
    state.value = current.copyWith(busy: true, message: null);
    String? failure;
    try {
      if (!await speechClient.isAvailable()) {
        failure =
            'No offline speech model is available. Use account recovery or install the device language model.';
      } else {
        final transcript = await speechClient.transcribeDetailed(
          pcm16: pcm16,
          sampleRate: sampleRate,
          channels: channels,
        );
        if (!transcript.isSuccess) {
          failure = transcript.error;
        } else {
          failure = await _verifyTranscriptAndSpeaker(
            transcript: transcript.text!,
            pcm16: pcm16,
            sampleRate: sampleRate,
            channels: channels,
            challenge: current.challenge,
          );
        }
      }
    } catch (error) {
      failure = 'Voice verification failed: $error';
    }
    if (failure == null) {
      state.value = current.copyWith(
        busy: false,
        locked: false,
        failedAttempts: 0,
        retryAtUtc: null,
        message: 'Voice and passphrase verified. Sonus Auris is unlocked.',
      );
      return state.value.message!;
    }
    final attempts = current.failedAttempts + 1;
    final lockout = attempts >= 5
        ? DateTime.now().toUtc().add(const Duration(seconds: 30))
        : null;
    state.value = current.copyWith(
      busy: false,
      locked: true,
      challenge: _newChallenge(),
      failedAttempts: attempts >= 5 ? 0 : attempts,
      retryAtUtc: lockout,
      message: failure,
    );
    return failure;
  }

  Future<String?> _verifyTranscriptAndSpeaker({
    required String transcript,
    required Uint8List pcm16,
    required int sampleRate,
    required int channels,
    required String challenge,
  }) async {
    final normalized = normalizeSpeech(transcript);
    final normalizedChallenge = normalizeSpeech(challenge);
    if (!normalized.endsWith(normalizedChallenge)) {
      return 'The randomized challenge words were missing or incorrect. Recognized: “$transcript”.';
    }
    final passphrase = normalized
        .substring(0, normalized.length - normalizedChallenge.length)
        .trim();
    final hmacKey = _hmacKey;
    final verifier = _verifier;
    if (hmacKey == null ||
        verifier == null ||
        !_constantTimeEquals(_digest(hmacKey, passphrase), verifier)) {
      return 'The spoken private passphrase did not match.';
    }
    final match = await voiceProfiles.match(
      mono: pcm16BytesToMonoDoubles(pcm16, channels),
      sampleRate: sampleRate,
      targetSampleId: _profileId,
    );
    if (match == null) {
      return 'The clip did not contain enough clear speech for speaker verification.';
    }
    if (!match.isMatch) {
      return 'The passphrase was correct, but the speaker match was only ${(match.similarity * 100).round()}%.';
    }
    return null;
  }

  Future<void> disable() async {
    await Future.wait([
      _secretStore.delete(key: _keyKey),
      _secretStore.delete(key: _verifierKey),
      _secretStore.delete(key: _profileIdKey),
      _secretStore.delete(key: _recoveryPendingKey),
    ]);
    _hmacKey = null;
    _verifier = null;
    _profileId = null;
    state.value = const VoiceUnlockSnapshot(
      message: 'Voice unlock is disabled.',
    );
  }

  Future<void> beginAccountRecovery() async {
    await _secretStore.write(key: _recoveryPendingKey, value: 'true');
    state.value = state.value.copyWith(
      locked: false,
      busy: false,
      accountRecoveryPending: true,
      message:
          'Account recovery requires a fresh email code and verified second factor.',
    );
  }

  Future<bool> completeAccountRecoveryAfterFreshAal2() async {
    final pending = await _secretStore.read(key: _recoveryPendingKey);
    if (pending != 'true') {
      return false;
    }
    await disable();
    return true;
  }

  String _newChallenge() {
    final pool = [..._challengeWords];
    pool.shuffle(_random);
    return pool.take(3).join(' ');
  }

  static Uint8List _digest(Uint8List key, String normalizedPassphrase) =>
      Uint8List.fromList(
        Hmac(sha256, key).convert(utf8.encode(normalizedPassphrase)).bytes,
      );

  static bool _constantTimeEquals(Uint8List left, Uint8List right) {
    if (left.length != right.length) {
      return false;
    }
    var difference = 0;
    for (var index = 0; index < left.length; index += 1) {
      difference |= left[index] ^ right[index];
    }
    return difference == 0;
  }

  static String normalizeSpeech(String value) => value
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9\s]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  static String? validatePassphrase(String normalizedPassphrase) {
    if (normalizedPassphrase.length < 12) {
      return 'Use a spoken passphrase with at least 12 characters.';
    }
    if (normalizedPassphrase.split(' ').length < 3) {
      return 'Use at least three words so the spoken passphrase is distinctive.';
    }
    return null;
  }

  void dispose() => state.dispose();
}
