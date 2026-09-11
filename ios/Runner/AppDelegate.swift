// iOS app delegate: registers plugins/bridges and routes scheduled-recording local notifications through the app so consent taps foreground it.
import AVFAudio
import CoreFoundation
import Flutter
import Foundation
import Speech
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Route scheduled-recording local notifications through the app so a tap on
    // the "scheduled recording is starting" consent prompt foregrounds the app
    // and flutter_local_notifications can deliver the launch/response payload.
    if #available(iOS 10.0, *) {
      UNUserNotificationCenter.current().delegate = self
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "IcloudBridge") {
      IcloudBridge.register(messenger: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "SleepSensorsBridge") {
      SleepSensorsBridge.register(messenger: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "DeviceStorageBridge") {
      DeviceStorageBridge.register(messenger: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "OnDeviceSpeechBridge") {
      OnDeviceSpeechBridge.register(messenger: registrar.messenger())
    }
    if #available(iOS 15.0, *),
       let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "ShazamBridge") {
      ShazamBridge.register(messenger: registrar.messenger())
    }
  }
}

/// Native side of `audio_dashcam/stt` for iOS.
///
/// The bridge transcribes only PCM already captured by Sonus Auris. It writes a
/// short temporary WAV inside the app sandbox, sets
/// `requiresOnDeviceRecognition`, refuses devices/locales without an installed
/// on-device model, and removes the temporary file on every completion path.
/// It never opens the microphone and never falls back to network recognition.
private final class OnDeviceSpeechBridge {
  private static let channelName = "audio_dashcam/stt"
  private static let timeoutSeconds: TimeInterval = 10
  private static var activeTask: SFSpeechRecognitionTask?

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: messenger
    )
    let instance = OnDeviceSpeechBridge()
    channel.setMethodCallHandler { call, result in
      instance.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "isAvailable":
      result(Self.isAvailable)
    case "transcribe":
      guard
        let arguments = call.arguments as? [String: Any],
        let typedPcm = arguments["pcm"] as? FlutterStandardTypedData
      else {
        result(Self.error(
          code: "bad_audio",
          message: "PCM audio is required."
        ))
        return
      }
      guard
        let sampleRate = Self.integerArgument(arguments["sampleRate"]),
        let channels = Self.integerArgument(arguments["channels"])
      else {
        result(Self.error(
          code: "bad_audio_format",
          message: "sampleRate and channels are required integers."
        ))
        return
      }
      transcribe(
        pcm: typedPcm.data,
        sampleRate: sampleRate,
        channels: channels,
        result: result
      )
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private static var isAvailable: Bool {
    guard
      SFSpeechRecognizer.authorizationStatus() == .authorized,
      let recognizer = SFSpeechRecognizer(locale: Locale.current)
    else {
      return false
    }
    return recognizer.isAvailable && recognizer.supportsOnDeviceRecognition
  }

  private func transcribe(
    pcm: Data,
    sampleRate: Int,
    channels: Int,
    result: @escaping FlutterResult
  ) {
    do {
      _ = try OnDeviceSpeechAudio.validate(
        pcmByteCount: pcm.count,
        sampleRate: sampleRate,
        channels: channels
      )
    } catch let validationError as OnDeviceSpeechAudioValidationError {
      result(Self.flutterError(for: validationError))
      return
    } catch {
      result(Self.error(
        code: "bad_audio_format",
        message: "The selected PCM clip has an invalid format."
      ))
      return
    }

    authorizeSpeechRecognition { [weak self] status in
      guard let self else {
        result(Self.error(
          code: "bridge_unavailable",
          message: "The on-device speech bridge is unavailable."
        ))
        return
      }
      guard status == .authorized else {
        result(Self.error(
          code: "speech_permission_denied",
          message: "Speech recognition permission is required for selected-audio transcription."
        ))
        return
      }
      self.startOnDeviceRecognition(
        pcm: pcm,
        sampleRate: sampleRate,
        channels: channels,
        result: result
      )
    }
  }

  private func authorizeSpeechRecognition(
    completion: @escaping (SFSpeechRecognizerAuthorizationStatus) -> Void
  ) {
    let status = SFSpeechRecognizer.authorizationStatus()
    guard status == .notDetermined else {
      completion(status)
      return
    }
    // This path is reached only after the user explicitly asks to transcribe or
    // analyze a selected clip. iOS remembers the answer, so later operations do
    // not reprompt unless the user changes it in Settings.
    SFSpeechRecognizer.requestAuthorization { status in
      DispatchQueue.main.async {
        completion(status)
      }
    }
  }

  private func startOnDeviceRecognition(
    pcm: Data,
    sampleRate: Int,
    channels: Int,
    result: @escaping FlutterResult
  ) {
    guard
      let recognizer = SFSpeechRecognizer(locale: Locale.current),
      recognizer.isAvailable,
      recognizer.supportsOnDeviceRecognition
    else {
      result(Self.error(
        code: "offline_model_unavailable",
        message: "No on-device speech recognition model is available for this language."
      ))
      return
    }

    let wav: Data
    do {
      wav = try OnDeviceSpeechAudio.makeWav(
        pcm: pcm,
        sampleRate: sampleRate,
        channels: channels
      )
    } catch let validationError as OnDeviceSpeechAudioValidationError {
      result(Self.flutterError(for: validationError))
      return
    } catch {
      result(Self.error(
        code: "bad_audio_format",
        message: "The selected PCM clip has an invalid format."
      ))
      return
    }

    let fileUrl = FileManager.default.temporaryDirectory
      .appendingPathComponent("sonus-stt-\(UUID().uuidString)")
      .appendingPathExtension("wav")
    do {
      try wav.write(to: fileUrl, options: [.atomic, .completeFileProtection])
    } catch {
      result(Self.error(
        code: "temporary_audio_failed",
        message: "The selected clip could not be prepared for local transcription."
      ))
      return
    }

    Self.activeTask?.cancel()
    let request = SFSpeechURLRecognitionRequest(url: fileUrl)
    request.requiresOnDeviceRecognition = true
    request.shouldReportPartialResults = false
    request.taskHint = .dictation

    var finished = false
    var task: SFSpeechRecognitionTask?
    let finish: (String?, FlutterError?) -> Void = { text, error in
      DispatchQueue.main.async {
        guard !finished else { return }
        finished = true
        if let current = task, Self.activeTask === current {
          Self.activeTask = nil
        }
        task?.cancel()
        try? FileManager.default.removeItem(at: fileUrl)
        if let error {
          result(error)
        } else if let text = text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty {
          result(["text": text])
        } else {
          result(nil)
        }
      }
    }

    task = recognizer.recognitionTask(with: request) { recognition, error in
      if let recognition, recognition.isFinal {
        finish(recognition.bestTranscription.formattedString, nil)
      } else if let error = error as NSError? {
        finish(nil, Self.error(
          code: "offline_recognition_\(error.code)",
          message: "On-device speech recognition failed."
        ))
      }
    }
    Self.activeTask = task

    DispatchQueue.main.asyncAfter(deadline: .now() + Self.timeoutSeconds) {
      finish(nil, Self.error(
        code: "offline_recognition_timeout",
        message: "On-device speech recognition timed out."
      ))
    }
  }

  private static func integerArgument(_ value: Any?) -> Int? {
    guard
      let number = value as? NSNumber,
      CFGetTypeID(number) != CFBooleanGetTypeID()
    else {
      return nil
    }
    let candidate = number.doubleValue
    guard
      candidate.isFinite,
      candidate.rounded(.towardZero) == candidate,
      candidate >= 0,
      candidate <= 1_000_000
    else {
      return nil
    }
    return Int(candidate)
  }

  private static func flutterError(
    for validationError: OnDeviceSpeechAudioValidationError
  ) -> FlutterError {
    switch validationError {
    case .emptyAudio:
      return error(
        code: "bad_audio",
        message: "PCM audio is required."
      )
    case .incompleteFrame:
      return error(
        code: "bad_audio",
        message: "PCM16 audio must contain complete channel frames."
      )
    case .unsupportedFormat:
      return error(
        code: "bad_audio_format",
        message: "Unsupported PCM audio format."
      )
    case .clipTooLong:
      return error(
        code: "audio_too_long",
        message: "On-device transcription accepts clips up to 60 seconds."
      )
    }
  }

  private static func error(code: String, message: String) -> FlutterError {
    FlutterError(code: code, message: message, details: nil)
  }
}

// BEGIN SONUS_ON_DEVICE_SPEECH_AUDIO
// This Foundation-only region is extracted by
// scripts/test-on-device-speech-audio.sh so byte-level validation and RIFF
// generation remain executable even when hosted iOS runners are unavailable.
enum OnDeviceSpeechAudioValidationError: Error, Equatable {
  case emptyAudio
  case unsupportedFormat
  case incompleteFrame
  case clipTooLong
}

struct OnDeviceSpeechAudioFormat: Equatable {
  let sampleRate: Int
  let channels: Int
  let blockAlign: Int
  let frameCount: Int
}

enum OnDeviceSpeechAudio {
  static let bytesPerSample = 2
  static let minimumSampleRate = 8_000
  static let maximumSampleRate = 48_000
  static let maximumChannels = 2
  static let maximumClipSeconds = 60

  static func validate(
    pcmByteCount: Int,
    sampleRate: Int,
    channels: Int
  ) throws -> OnDeviceSpeechAudioFormat {
    guard pcmByteCount > 0 else {
      throw OnDeviceSpeechAudioValidationError.emptyAudio
    }
    guard
      (minimumSampleRate...maximumSampleRate).contains(sampleRate),
      (1...maximumChannels).contains(channels)
    else {
      throw OnDeviceSpeechAudioValidationError.unsupportedFormat
    }

    let blockAlign = channels * bytesPerSample
    guard pcmByteCount.isMultiple(of: blockAlign) else {
      throw OnDeviceSpeechAudioValidationError.incompleteFrame
    }
    let frameCount = pcmByteCount / blockAlign
    let maximumFrames = sampleRate * maximumClipSeconds
    guard frameCount <= maximumFrames else {
      throw OnDeviceSpeechAudioValidationError.clipTooLong
    }

    return OnDeviceSpeechAudioFormat(
      sampleRate: sampleRate,
      channels: channels,
      blockAlign: blockAlign,
      frameCount: frameCount
    )
  }

  static func makeWav(
    pcm: Data,
    sampleRate: Int,
    channels: Int
  ) throws -> Data {
    let format = try validate(
      pcmByteCount: pcm.count,
      sampleRate: sampleRate,
      channels: channels
    )
    let payloadBytes = UInt32(pcm.count)
    let blockAlign = UInt16(format.blockAlign)
    let byteRate = UInt32(format.sampleRate * format.blockAlign)

    var wav = Data(capacity: 44 + pcm.count)
    wav.appendAscii("RIFF")
    wav.appendLittleEndian(UInt32(36) + payloadBytes)
    wav.appendAscii("WAVE")
    wav.appendAscii("fmt ")
    wav.appendLittleEndian(UInt32(16))
    wav.appendLittleEndian(UInt16(1)) // PCM
    wav.appendLittleEndian(UInt16(format.channels))
    wav.appendLittleEndian(UInt32(format.sampleRate))
    wav.appendLittleEndian(byteRate)
    wav.appendLittleEndian(blockAlign)
    wav.appendLittleEndian(UInt16(16)) // bits per sample
    wav.appendAscii("data")
    wav.appendLittleEndian(payloadBytes)
    wav.append(pcm)
    return wav
  }
}

extension Data {
  mutating func appendAscii(_ value: String) {
    append(contentsOf: value.utf8)
  }

  mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
    var littleEndian = value.littleEndian
    Swift.withUnsafeBytes(of: &littleEndian) { bytes in
      append(contentsOf: bytes)
    }
  }
}
// END SONUS_ON_DEVICE_SPEECH_AUDIO
