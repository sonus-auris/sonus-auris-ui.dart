/// Why a captured PCM16 clip was refused before platform speech recognition.
enum OnDeviceSpeechAudioRejection {
  emptyAudio,
  unsupportedFormat,
  incompleteFrame,
  clipTooLong,
}

/// Deterministic admission policy shared by Dart and the native STT bridges.
///
/// The policy operates only on byte counts and public format metadata. It never
/// inspects, copies, logs, or persists audio content.
abstract final class OnDeviceSpeechAudioPolicy {
  static const int bytesPerSample = 2;
  static const int minimumSampleRate = 8000;
  static const int maximumSampleRate = 48000;
  static const int maximumChannels = 2;
  static const int maximumClipSeconds = 60;

  static OnDeviceSpeechAudioRejection? validate({
    required int pcmByteCount,
    required int sampleRate,
    required int channels,
  }) {
    if (pcmByteCount <= 0) {
      return OnDeviceSpeechAudioRejection.emptyAudio;
    }
    if (sampleRate < minimumSampleRate ||
        sampleRate > maximumSampleRate ||
        channels < 1 ||
        channels > maximumChannels) {
      return OnDeviceSpeechAudioRejection.unsupportedFormat;
    }

    final blockAlign = channels * bytesPerSample;
    if (pcmByteCount % blockAlign != 0) {
      return OnDeviceSpeechAudioRejection.incompleteFrame;
    }
    final frameCount = pcmByteCount ~/ blockAlign;
    if (frameCount > sampleRate * maximumClipSeconds) {
      return OnDeviceSpeechAudioRejection.clipTooLong;
    }
    return null;
  }

  static String userMessage(OnDeviceSpeechAudioRejection rejection) {
    return switch (rejection) {
      OnDeviceSpeechAudioRejection.emptyAudio => 'The voice clip was empty.',
      OnDeviceSpeechAudioRejection.unsupportedFormat =>
        'The voice clip has an unsupported PCM audio format.',
      OnDeviceSpeechAudioRejection.incompleteFrame =>
        'PCM16 audio must contain complete channel frames.',
      OnDeviceSpeechAudioRejection.clipTooLong =>
        'On-device transcription accepts clips up to 60 seconds.',
    };
  }
}
