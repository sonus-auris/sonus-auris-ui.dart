import Foundation

@main
enum OnDeviceSpeechAudioTests {
  static func main() throws {
    var assertions = 0

    func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
      assertions += 1
      guard condition() else {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
      }
    }

    func expectError(
      _ expected: OnDeviceSpeechAudioValidationError,
      _ operation: () throws -> Void,
      _ message: String
    ) {
      assertions += 1
      do {
        try operation()
        fputs("FAIL: \(message) (no error)\n", stderr)
        exit(1)
      } catch let error as OnDeviceSpeechAudioValidationError {
        guard error == expected else {
          fputs("FAIL: \(message) (got \(error))\n", stderr)
          exit(1)
        }
      } catch {
        fputs("FAIL: \(message) (unexpected \(error))\n", stderr)
        exit(1)
      }
    }

    func littleEndianUInt16(_ data: Data, at offset: Int) -> UInt16 {
      UInt16(data[offset]) | UInt16(data[offset + 1]) << 8
    }

    func littleEndianUInt32(_ data: Data, at offset: Int) -> UInt32 {
      UInt32(data[offset]) |
        UInt32(data[offset + 1]) << 8 |
        UInt32(data[offset + 2]) << 16 |
        UInt32(data[offset + 3]) << 24
    }

    expectError(.emptyAudio, {
      _ = try OnDeviceSpeechAudio.validate(
        pcmByteCount: 0,
        sampleRate: 16_000,
        channels: 1
      )
    }, "empty audio must fail closed")

    for (rate, channels) in [
      (7_999, 1),
      (48_001, 1),
      (16_000, 0),
      (16_000, 3),
    ] {
      expectError(.unsupportedFormat, {
        _ = try OnDeviceSpeechAudio.validate(
          pcmByteCount: 4,
          sampleRate: rate,
          channels: channels
        )
      }, "unsupported format \(rate)Hz/\(channels)ch must fail")
    }

    expectError(.incompleteFrame, {
      _ = try OnDeviceSpeechAudio.validate(
        pcmByteCount: 3,
        sampleRate: 16_000,
        channels: 1
      )
    }, "mono PCM16 must contain complete two-byte samples")

    expectError(.incompleteFrame, {
      _ = try OnDeviceSpeechAudio.validate(
        pcmByteCount: 6,
        sampleRate: 16_000,
        channels: 2
      )
    }, "stereo PCM16 must contain complete four-byte frames")

    let exactMaximumBytes = 48_000 * 2 * 2 * 60
    let exactMaximum = try OnDeviceSpeechAudio.validate(
      pcmByteCount: exactMaximumBytes,
      sampleRate: 48_000,
      channels: 2
    )
    expect(
      exactMaximum.frameCount == 48_000 * 60,
      "exact 60-second clip should pass"
    )

    expectError(.clipTooLong, {
      _ = try OnDeviceSpeechAudio.validate(
        pcmByteCount: exactMaximumBytes + 4,
        sampleRate: 48_000,
        channels: 2
      )
    }, "one frame beyond 60 seconds must fail")

    let pcm = Data([0x01, 0x02, 0x03, 0x04])
    let wav = try OnDeviceSpeechAudio.makeWav(
      pcm: pcm,
      sampleRate: 16_000,
      channels: 1
    )
    expect(wav.count == 48, "WAV must contain a 44-byte header plus payload")
    expect(String(data: wav[0..<4], encoding: .ascii) == "RIFF", "RIFF marker")
    expect(littleEndianUInt32(wav, at: 4) == 40, "RIFF chunk length")
    expect(String(data: wav[8..<12], encoding: .ascii) == "WAVE", "WAVE marker")
    expect(littleEndianUInt16(wav, at: 20) == 1, "PCM encoding")
    expect(littleEndianUInt16(wav, at: 22) == 1, "channel count")
    expect(littleEndianUInt32(wav, at: 24) == 16_000, "sample rate")
    expect(littleEndianUInt32(wav, at: 28) == 32_000, "byte rate")
    expect(littleEndianUInt16(wav, at: 32) == 2, "block align")
    expect(littleEndianUInt16(wav, at: 34) == 16, "bits per sample")
    expect(String(data: wav[36..<40], encoding: .ascii) == "data", "data marker")
    expect(littleEndianUInt32(wav, at: 40) == 4, "payload length")
    expect(Data(wav[44...]) == pcm, "payload must be unchanged")

    print("on-device speech audio policy: \(assertions) assertions passed")
  }
}
