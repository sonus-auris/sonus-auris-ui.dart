// Short-lived PCM capture used only when the rolling recorder is idle.
import 'dart:async';
import 'dart:typed_data';

import 'package:record/record.dart';

class VoiceChallengeClip {
  const VoiceChallengeClip({
    required this.bytes,
    required this.sampleRate,
    required this.channels,
  });

  final Uint8List bytes;
  final int sampleRate;
  final int channels;
}

class VoiceChallengeRecorder {
  VoiceChallengeRecorder({AudioRecorder? recorder})
    : _recorder = recorder ?? AudioRecorder();

  final AudioRecorder _recorder;
  bool _busy = false;

  Future<VoiceChallengeClip> capture({
    Duration duration = const Duration(seconds: 8),
  }) async {
    if (_busy) {
      throw StateError('A voice capture is already running.');
    }
    _busy = true;
    StreamSubscription<Uint8List>? subscription;
    final chunks = <Uint8List>[];
    try {
      if (!await _recorder.hasPermission(request: true)) {
        throw StateError('Microphone permission was not granted.');
      }
      if (!await _recorder.isEncoderSupported(AudioEncoder.pcm16bits)) {
        throw StateError('PCM voice capture is not supported on this device.');
      }
      final stream = await _recorder.startStream(
        const RecordConfig(
          encoder: AudioEncoder.pcm16bits,
          sampleRate: 16000,
          numChannels: 1,
          autoGain: true,
          echoCancel: true,
          noiseSuppress: true,
          audioInterruption: AudioInterruptionMode.pause,
          streamBufferSize: 3200,
        ),
      );
      subscription = stream.listen(chunks.add);
      await Future<void>.delayed(duration);
      await _recorder.stop();
      await subscription.cancel();
      final builder = BytesBuilder(copy: false);
      for (final chunk in chunks) {
        builder.add(chunk);
      }
      final bytes = builder.takeBytes();
      if (bytes.length < 16000) {
        throw StateError('The voice clip was too short. Please try again.');
      }
      return VoiceChallengeClip(bytes: bytes, sampleRate: 16000, channels: 1);
    } finally {
      await subscription?.cancel();
      if (await _recorder.isRecording()) {
        await _recorder.stop();
      }
      _busy = false;
    }
  }

  Future<void> dispose() => _recorder.dispose();
}
