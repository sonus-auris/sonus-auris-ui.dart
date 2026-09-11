import 'package:audio_dashcam/src/services/on_device_speech_audio_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('OnDeviceSpeechAudioPolicy', () {
    test('rejects empty audio before native dispatch', () {
      expect(
        OnDeviceSpeechAudioPolicy.validate(
          pcmByteCount: 0,
          sampleRate: 16000,
          channels: 1,
        ),
        OnDeviceSpeechAudioRejection.emptyAudio,
      );
    });

    test('rejects unsupported rates and channel counts', () {
      for (final input in <(int, int)>[
        (7999, 1),
        (48001, 1),
        (16000, 0),
        (16000, 3),
      ]) {
        expect(
          OnDeviceSpeechAudioPolicy.validate(
            pcmByteCount: 4,
            sampleRate: input.$1,
            channels: input.$2,
          ),
          OnDeviceSpeechAudioRejection.unsupportedFormat,
          reason: '${input.$1} Hz / ${input.$2} channels must fail closed',
        );
      }
    });

    test('uses complete channel frames rather than two-byte samples', () {
      expect(
        OnDeviceSpeechAudioPolicy.validate(
          pcmByteCount: 3,
          sampleRate: 16000,
          channels: 1,
        ),
        OnDeviceSpeechAudioRejection.incompleteFrame,
      );
      expect(
        OnDeviceSpeechAudioPolicy.validate(
          pcmByteCount: 6,
          sampleRate: 16000,
          channels: 2,
        ),
        OnDeviceSpeechAudioRejection.incompleteFrame,
        reason: 'stereo PCM16 frames are four bytes wide',
      );
    });

    test('accepts exactly 60 seconds at the maximum format', () {
      const bytes = 48000 * 2 * 2 * 60;
      expect(
        OnDeviceSpeechAudioPolicy.validate(
          pcmByteCount: bytes,
          sampleRate: 48000,
          channels: 2,
        ),
        isNull,
      );
    });

    test('rejects one frame beyond the 60-second boundary', () {
      const bytes = 48000 * 2 * 2 * 60 + 4;
      expect(
        OnDeviceSpeechAudioPolicy.validate(
          pcmByteCount: bytes,
          sampleRate: 48000,
          channels: 2,
        ),
        OnDeviceSpeechAudioRejection.clipTooLong,
      );
    });

    test('safe user messages disclose no audio content or metadata values', () {
      for (final rejection in OnDeviceSpeechAudioRejection.values) {
        final message = OnDeviceSpeechAudioPolicy.userMessage(rejection);
        expect(message, isNotEmpty);
        expect(message, isNot(contains('pcmByteCount')));
        expect(message, isNot(contains('sampleRate')));
        expect(message, isNot(contains('channels=')));
      }
    });
  });
}
