// iOS app delegate: registers plugins/bridges and routes scheduled-recording local notifications through the app so consent taps foreground it.
import AVFAudio
import Flutter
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
      let sampleRate = (arguments["sampleRate"] as? NSNumber)?.intValue ?? 16_000
      let channels = (arguments["channels"] as? NSNumber)?.intValue ?? 1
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
    guard !pcm.isEmpty, pcm.count.isMultiple(of: 2) else {
      result(Self.error(
        code: "bad_audio",
        message: "PCM16 audio must contain complete samples."
      ))
      return
    }
    guard (8_000...48_000).contains(sampleRate), (1...2).contains(channels) else {
      result(Self.error(
        code: "bad_audio_format",
        message: "Unsupported PCM audio format."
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
    guard let wav = Self.makeWav(
      pcm: pcm,
      sampleRate: sampleRate,
      channels: channels
    ) else {
      result(Self.error(
        code: "bad_audio_format",
        message: "The selected clip is too large or has an invalid PCM format."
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

  private static func makeWav(
    pcm: Data,
    sampleRate: Int,
    channels: Int
  ) -> Data? {
    let bytesPerSample = 2
    guard
      pcm.count <= Int(UInt32.max) - 36,
      sampleRate <= Int(UInt32.max) / (channels * bytesPerSample)
    else {
      return nil
    }

    let blockAlign = UInt16(channels * bytesPerSample)
    let byteRate = UInt32(sampleRate * channels * bytesPerSample)
    var wav = Data()
    wav.appendAscii("RIFF")
    wav.appendLittleEndian(UInt32(36 + pcm.count))
    wav.appendAscii("WAVE")
    wav.appendAscii("fmt ")
    wav.appendLittleEndian(UInt32(16))
    wav.appendLittleEndian(UInt16(1)) // PCM
    wav.appendLittleEndian(UInt16(channels))
    wav.appendLittleEndian(UInt32(sampleRate))
    wav.appendLittleEndian(byteRate)
    wav.appendLittleEndian(blockAlign)
    wav.appendLittleEndian(UInt16(16)) // bits per sample
    wav.appendAscii("data")
    wav.appendLittleEndian(UInt32(pcm.count))
    wav.append(pcm)
    return wav
  }

  private static func error(code: String, message: String) -> FlutterError {
    FlutterError(code: code, message: message, details: nil)
  }
}

private extension Data {
  mutating func appendAscii(_ value: String) {
    append(value.data(using: .ascii) ?? Data())
  }

  mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
    var littleEndian = value.littleEndian
    Swift.withUnsafeBytes(of: &littleEndian) { bytes in
      append(contentsOf: bytes)
    }
  }
}
