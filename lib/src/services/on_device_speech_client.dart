// Dart side of the on-device (offline) speech-recognition bridge, keeping transcription inside the local plaintext window.
import 'dart:async';

import 'package:flutter/services.dart';

import '../platform/runtime_platform.dart';
import 'on_device_speech_audio_policy.dart';

class OnDeviceTranscriptionResult {
  const OnDeviceTranscriptionResult({this.text, this.error});

  final String? text;
  final String? error;

  bool get isSuccess => text != null && text!.trim().isNotEmpty;
}

/// Dart side of the **on-device** speech-recognition bridge.
///
/// Because audio is encrypted before it leaves the phone, transcription has to
/// happen here, inside the local plaintext window — the cloud only ever holds
/// ciphertext it can't read. This bridge runs the platform's *offline*
/// recognizer and never sends audio anywhere:
///
///   * iOS — `SFSpeechRecognizer` with `requiresOnDeviceRecognition = true`
///     (falls back to unavailable rather than going to Apple's servers).
///   * Android — `SpeechRecognizer` with an on-device recognition model.
///
/// The native side is expected to register a `audio_dashcam/stt` method channel
/// exposing:
///   * `isAvailable` → bool — an on-device model is installed & usable.
///   * `transcribe` { pcm: Uint8List, sampleRate: int, channels: int }
///       → { text: String } | null
///
/// Clips are admitted only when they are complete mono/stereo PCM16 frames at
/// 8–48 kHz and at most 60 seconds long. All methods fail soft (return
/// null/false) so a missing model or platform error never breaks capture or
/// analysis.
class OnDeviceSpeechClient {
  OnDeviceSpeechClient({
    MethodChannel? channel,
    this.timeout = const Duration(seconds: 12),
  }) : _channel = channel ?? const MethodChannel('audio_dashcam/stt');

  final MethodChannel _channel;
  final Duration timeout;

  /// Whether on-device speech recognition is plausibly supported on this OS.
  /// The authoritative check is [isAvailable], which asks the native model.
  bool get isSupported => RuntimePlatform.isIOS || RuntimePlatform.isAndroid;

  /// Asks the native layer whether an on-device recognition model is installed
  /// and ready. Returns false on any error or unsupported platform.
  Future<bool> isAvailable() async {
    if (!isSupported) {
      return false;
    }
    try {
      return await _channel
              .invokeMethod<bool>('isAvailable')
              .timeout(timeout) ??
          false;
    } on TimeoutException {
      return false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Transcribes a short clip of interleaved PCM16 entirely on-device. Returns
  /// the transcript, or null when unsupported, unavailable, or nothing was
  /// recognised. Audio never leaves the device.
  Future<String?> transcribe({
    required Uint8List pcm16,
    required int sampleRate,
    required int channels,
  }) async {
    final result = await transcribeDetailed(
      pcm16: pcm16,
      sampleRate: sampleRate,
      channels: channels,
    );
    return result.text;
  }

  /// Same on-device operation as [transcribe], but preserves a safe native
  /// error for user-visible security flows such as voice unlock.
  Future<OnDeviceTranscriptionResult> transcribeDetailed({
    required Uint8List pcm16,
    required int sampleRate,
    required int channels,
  }) async {
    if (!isSupported) {
      return const OnDeviceTranscriptionResult(
        error:
            'On-device speech recognition is not supported on this platform.',
      );
    }
    final rejection = OnDeviceSpeechAudioPolicy.validate(
      pcmByteCount: pcm16.length,
      sampleRate: sampleRate,
      channels: channels,
    );
    if (rejection != null) {
      return OnDeviceTranscriptionResult(
        error: OnDeviceSpeechAudioPolicy.userMessage(rejection),
      );
    }
    try {
      final result = await _channel
          .invokeMapMethod<String, Object?>('transcribe', {
            'pcm': pcm16,
            'sampleRate': sampleRate,
            'channels': channels,
          })
          .timeout(timeout);
      final text = (result?['text'] as String?)?.trim();
      if (text == null || text.isEmpty) {
        return const OnDeviceTranscriptionResult(
          error: 'No clear speech was recognized. Please try again.',
        );
      }
      return OnDeviceTranscriptionResult(text: text);
    } on TimeoutException {
      return const OnDeviceTranscriptionResult(
        error: 'On-device speech recognition timed out.',
      );
    } on PlatformException catch (error) {
      return OnDeviceTranscriptionResult(
        error: error.message?.trim().isNotEmpty == true
            ? error.message!.trim()
            : 'On-device speech recognition failed (${error.code}).',
      );
    } on MissingPluginException {
      return const OnDeviceTranscriptionResult(
        error: 'This build does not include the on-device speech recognizer.',
      );
    }
  }
}
