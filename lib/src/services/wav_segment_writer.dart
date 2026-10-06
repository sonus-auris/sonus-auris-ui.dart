// Streams PCM samples into a growable WAV file and keeps a crash-recoverable
// RIFF/data header durably checkpointed while capture is still active.
import 'dart:io';
import 'dart:typed_data';

class WavSegmentWriter {
  WavSegmentWriter._({
    required this.path,
    required this.sampleRate,
    required this.channels,
    required this._file,
    required this.durabilityInterval,
    required DateTime openedAt,
  }) : _lastDurabilityCheckpoint = openedAt;

  /// Bound the amount of audio that can exist only in userspace / OS buffers.
  /// A one-second default keeps the durability window small without forcing an
  /// fsync for every ~100 ms microphone callback.
  static const defaultDurabilityInterval = Duration(seconds: 1);

  final String path;
  final int sampleRate;
  final int channels;
  final Duration durabilityInterval;
  final RandomAccessFile _file;
  int _pcmBytes = 0;
  bool _closed = false;
  DateTime _lastDurabilityCheckpoint;

  int get pcmBytes => _pcmBytes;

  int get sampleCount {
    final frameSize = channels * 2;
    if (frameSize <= 0) {
      return 0;
    }
    return _pcmBytes ~/ frameSize;
  }

  static Future<WavSegmentWriter> open({
    required String path,
    required int sampleRate,
    required int channels,
    Duration durabilityInterval = defaultDurabilityInterval,
  }) async {
    final output = File(path);
    if (!await output.parent.exists()) {
      await output.parent.create(recursive: true);
    }

    // Write directly to the discoverable final path. If the process is killed,
    // SegmentIndex orphan recovery can see this WAV on the next launch instead
    // of stranding the current recording in an ignored `.part` file.
    final file = await output.open(mode: FileMode.write);
    final openedAt = DateTime.now().toUtc();
    final writer = WavSegmentWriter._(
      path: path,
      sampleRate: sampleRate,
      channels: channels,
      file: file,
      durabilityInterval: durabilityInterval,
      openedAt: openedAt,
    );

    // The file is a valid empty WAV from the moment open() completes. This also
    // establishes the file on durable storage before microphone data arrives.
    await file.writeFrom(writer._header());
    await file.flush();
    return writer;
  }

  Future<void> write(Uint8List bytes) async {
    if (_closed || bytes.isEmpty) {
      return;
    }
    await _file.writeFrom(bytes);
    _pcmBytes += bytes.length;

    final now = DateTime.now().toUtc();
    if (durabilityInterval == Duration.zero ||
        now.difference(_lastDurabilityCheckpoint) >= durabilityInterval) {
      await checkpoint(now: now);
    }
  }

  /// Makes all PCM written so far independently playable and asks the OS to
  /// flush it to storage. Capture can continue appending immediately afterward.
  Future<void> checkpoint({DateTime? now}) async {
    if (_closed) {
      return;
    }
    await _file.setPosition(0);
    await _file.writeFrom(_header());
    await _file.setPosition(44 + _pcmBytes);
    await _file.flush();
    _lastDurabilityCheckpoint = (now ?? DateTime.now()).toUtc();
  }

  Future<File> close() async {
    if (_closed) {
      return File(path);
    }
    await checkpoint();
    _closed = true;
    await _file.close();
    return File(path);
  }

  Future<void> cancel() async {
    if (!_closed) {
      _closed = true;
      await _file.close();
    }
    final output = File(path);
    if (await output.exists()) {
      await output.delete();
    }
    // Delete legacy/in-flight temp output too, so upgrading from an older build
    // cannot leave plaintext debris behind after an explicit cancel.
    final legacyPart = File('$path.part');
    if (await legacyPart.exists()) {
      await legacyPart.delete();
    }
  }

  Uint8List _header() {
    final byteRate = sampleRate * channels * 2;
    final blockAlign = channels * 2;
    final dataSize = _pcmBytes;
    final riffSize = 36 + dataSize;
    final data = ByteData(44);
    _writeAscii(data, 0, 'RIFF');
    data.setUint32(4, riffSize, Endian.little);
    _writeAscii(data, 8, 'WAVE');
    _writeAscii(data, 12, 'fmt ');
    data.setUint32(16, 16, Endian.little);
    data.setUint16(20, 1, Endian.little);
    data.setUint16(22, channels, Endian.little);
    data.setUint32(24, sampleRate, Endian.little);
    data.setUint32(28, byteRate, Endian.little);
    data.setUint16(32, blockAlign, Endian.little);
    data.setUint16(34, 16, Endian.little);
    _writeAscii(data, 36, 'data');
    data.setUint32(40, dataSize, Endian.little);
    return data.buffer.asUint8List();
  }

  void _writeAscii(ByteData data, int offset, String value) {
    for (var i = 0; i < value.length; i += 1) {
      data.setUint8(offset + i, value.codeUnitAt(i));
    }
  }
}
