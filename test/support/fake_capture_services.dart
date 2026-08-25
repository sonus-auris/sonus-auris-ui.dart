// Test doubles for the six AppController dependencies that have no injection
// seam narrow enough to fake through, so the action-matrix harness can boot a
// real `AppController` with no microphone, no plugins and no device.
//
// Every other dependency is faked through a seam that already exists:
//   * HTTP-only clients        -> `MockClient` from package:http/testing.dart
//   * the three realtime clients -> `FakeWebSocketTransport` (fake_web_socket_channel.dart)
//   * `SettingsStore`          -> `secretValueStore:`
//   * `SegmentIndex`           -> `baseDirectoryProvider:`
//   * `RecordingScheduler`     -> `platform: NoopSchedulePlatform, observeAppLifecycle: false`
//   * `ContextTriggerService`  -> `sources: const []`
//
// Each fake follows `test/support/fake_web_socket_channel.dart`'s convention:
// implement exactly the members production touches, and let `noSuchMethod`
// throw for everything else. A `NoSuchMethodError` from one of these is the
// desired outcome -- it means `AppController` grew a dependency the double does
// not model, and the harness should learn about that loudly rather than quietly
// returning a default.

import 'dart:async';
import 'dart:typed_data';

import 'package:audio_dashcam/src/models/acoustic_detection.dart';
import 'package:audio_dashcam/src/models/app_config.dart';
import 'package:audio_dashcam/src/models/audio_trigger_event.dart';
import 'package:audio_dashcam/src/services/playback_session_policy.dart';
import 'package:audio_dashcam/src/services/playback_timeline.dart';
import 'package:audio_dashcam/src/models/context_trigger.dart';
import 'package:audio_dashcam/src/models/geo_tag.dart';
import 'package:audio_dashcam/src/models/playback_snapshot.dart';
import 'package:audio_dashcam/src/models/recorder_snapshot.dart';
import 'package:audio_dashcam/src/models/recording_segment.dart';
import 'package:audio_dashcam/src/services/background_capture_service.dart';
import 'package:audio_dashcam/src/services/local_notifications_service.dart';
import 'package:audio_dashcam/src/services/location_service.dart';
import 'package:audio_dashcam/src/services/playback_service.dart';
import 'package:audio_dashcam/src/services/recording_feedback.dart';
import 'package:audio_dashcam/src/services/segment_recorder.dart';
import 'package:record/record.dart' show InputDevice;
import 'package:rxdart/rxdart.dart';

/// A drivable stand-in for the real capture pipeline.
///
/// The action matrix needs to fire `CAPTURE_STREAM_ERROR`, `WATCHDOG_TICK`,
/// `AUDIO_INTERRUPT_BEGIN` and friends on demand, which is exactly what the
/// production recorder hides behind a live microphone. Every one of those is a
/// method here.
class FakeSegmentRecorder implements SegmentRecorder {
  FakeSegmentRecorder();

  final BehaviorSubject<RecorderSnapshot> _snapshots =
      BehaviorSubject<RecorderSnapshot>.seeded(const RecorderSnapshot.idle());
  final PublishSubject<RecordingSegment> _closedSegments = PublishSubject();
  final PublishSubject<AudioTriggerEvent> _triggerEvents = PublishSubject();
  final PublishSubject<AcousticDetection> _detections = PublishSubject();
  final PublishSubject<String> _resumeRequests = PublishSubject();

  /// Set to make the next `start()` throw, which is how a denied microphone
  /// permission surfaces out of the production recorder.
  Object? failNextStartWith;

  bool _running = false;
  int startCalls = 0;
  int stopCalls = 0;
  int reconfigureCalls = 0;
  AppConfig? lastConfig;

  @override
  bool get isRecording => _running;

  @override
  ValueStream<RecorderSnapshot> get snapshots => _snapshots.stream;

  @override
  Stream<RecordingSegment> get closedSegments => _closedSegments.stream;

  @override
  Stream<AudioTriggerEvent> get triggerEvents => _triggerEvents.stream;

  @override
  Stream<AcousticDetection> get detections => _detections.stream;

  @override
  Stream<String> get resumeRequests => _resumeRequests.stream;

  @override
  Future<void> start(AppConfig config) async {
    startCalls += 1;
    lastConfig = config;
    final failure = failNextStartWith;
    if (failure != null) {
      failNextStartWith = null;
      _running = false;
      _snapshots.add(
        const RecorderSnapshot.idle().copyWith(error: failure.toString()),
      );
      throw failure;
    }
    _running = true;
    _snapshots.add(
      RecorderSnapshot(
        isRecording: true,
        isStarting: false,
        activeSegmentPath: '/fake/segment-$startCalls.wav',
        activeSegmentStartedAtUtc: DateTime.utc(2026, 1, 1),
      ),
    );
  }

  @override
  Future<void> stop() async {
    stopCalls += 1;
    _running = false;
    _snapshots.add(const RecorderSnapshot.idle());
  }

  @override
  Future<RecordingHandoffResult> reconfigure(AppConfig next) async {
    reconfigureCalls += 1;
    lastConfig = next;
    return const RecordingHandoffResult(
      handoffId: 'fake-handoff',
      fromCaptureSessionId: 'fake-from',
      toCaptureSessionId: 'fake-to',
      overlap: Duration.zero,
    );
  }

  @override
  Future<void> dispose() async {
    await _snapshots.close();
    await _closedSegments.close();
    await _triggerEvents.close();
    await _detections.close();
    await _resumeRequests.close();
  }

  @override
  ({Uint8List bytes, int sampleRate, int channels})? recentAudio({
    Duration window = const Duration(seconds: 6),
  }) {
    if (!_running) return null;
    return (bytes: Uint8List(320), sampleRate: 16000, channels: 1);
  }

  @override
  Future<List<InputDevice>> listInputDevices() async => const <InputDevice>[];

  @override
  Future<void> selectInputDevice(String? deviceId) async {}

  @override
  void forceHighQualityFor(Duration duration) {}

  @override
  void clearForcedHighQuality() {}

  @override
  void boostQualityForKeyword(Duration window) {}

  // ---- test drivers, not part of the production interface -----------------

  /// The PCM stream errors. Production routes this to `onCaptureError`, which
  /// latches a resume request.
  void driveStreamError(String reason) {
    _running = false;
    _snapshots.add(const RecorderSnapshot.idle().copyWith(error: reason));
    _resumeRequests.add(reason);
  }

  /// The stall watchdog fires without the stream having gone down: capture is
  /// still believed to be running, which is the whole point of the watchdog.
  void driveStall() => _resumeRequests.add('capture stalled');

  /// A segment boundary closes, which is what kicks the drain and retention.
  void driveClosedSegment(RecordingSegment segment) =>
      _closedSegments.add(segment);

  void driveDetection(AcousticDetection detection) =>
      _detections.add(detection);

  void driveTrigger(AudioTriggerEvent event) => _triggerEvents.add(event);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakePlaybackService implements PlaybackService {
  final BehaviorSubject<PlaybackSnapshot> _snapshots =
      BehaviorSubject<PlaybackSnapshot>.seeded(const PlaybackSnapshot.empty());

  int playSegmentsCalls = 0;
  int playRangeCalls = 0;
  int playSegmentCalls = 0;
  int resumeCalls = 0;
  int pauseCalls = 0;
  int stopCalls = 0;

  /// Every position `seek` was asked for, in order. The scrubber issues several
  /// per drag, so a test that only records the last one cannot tell a coalesced
  /// drag from a dropped one.
  final List<Duration> seekTargets = <Duration>[];

  /// What the fake reports as loaded. Tests that care about the scrubber set
  /// this so `timeline.total` is a real extent rather than zero.
  PlaybackTimeline fakeTimeline = const PlaybackTimeline.empty();

  @override
  ValueStream<PlaybackSnapshot> get snapshots => _snapshots.stream;

  @override
  PlaybackTimeline get timeline => fakeTimeline;

  @override
  PlaybackSessionState get session => const PlaybackSessionState.idle();

  @override
  Future<void> playSegment(RecordingSegment segment) async {
    playSegmentCalls += 1;
    _snapshots.add(
      PlaybackSnapshot(
        isLoaded: true,
        isPlaying: true,
        position: Duration.zero,
        duration: fakeTimeline.isEmpty
            ? const Duration(minutes: 1)
            : fakeTimeline.total,
        currentIndex: fakeTimeline.isEmpty
            ? null
            : fakeTimeline.positionOfSegment(segment.id) == null
            ? null
            : fakeTimeline
                  .locate(fakeTimeline.positionOfSegment(segment.id)!)
                  ?.index,
      ),
    );
  }

  @override
  Future<void> seek(Duration timelinePosition) async {
    seekTargets.add(timelinePosition);
    _snapshots.add(_snapshots.value.copyWith(position: timelinePosition));
  }

  @override
  Future<void> resume() async {
    resumeCalls += 1;
    _snapshots.add(_snapshots.value.copyWith(isPlaying: true));
  }

  @override
  Future<void> playSegments(List<RecordingSegment> segments) async {
    playSegmentsCalls += 1;
    _snapshots.add(
      const PlaybackSnapshot(
        isLoaded: true,
        isPlaying: true,
        position: Duration.zero,
        duration: Duration(minutes: 1),
      ),
    );
  }

  @override
  Future<void> playRange(
    List<RecordingSegment> segments,
    DateTime startUtc,
    DateTime endUtc, {
    bool loop = false,
  }) async {
    playRangeCalls += 1;
    _snapshots.add(
      const PlaybackSnapshot(
        isLoaded: true,
        isPlaying: true,
        position: Duration.zero,
        duration: Duration(minutes: 1),
      ),
    );
  }

  @override
  Future<void> pause() async {
    pauseCalls += 1;
    _snapshots.add(_snapshots.value.copyWith(isPlaying: false));
  }

  @override
  Future<void> stop() async {
    stopCalls += 1;
    _snapshots.add(const PlaybackSnapshot.empty());
  }

  @override
  Future<void> dispose() async {
    await _snapshots.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeRecordingFeedback implements RecordingFeedback {
  final List<String> spoken = <String>[];
  int chimes = 0;

  @override
  bool enabled = false;

  @override
  Future<void> say(String phrase, {bool force = false}) async {
    spoken.add(phrase);
  }

  @override
  Future<void> chime() async {
    chimes += 1;
  }

  @override
  Future<void> ding() => chime();

  @override
  Future<void> dispose() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeLocalNotifications implements LocalNotificationsService {
  bool permissionGranted = true;
  bool launchedFromConsentPrompt = false;
  final List<ContextTriggerEvent> consentPrompts = <ContextTriggerEvent>[];
  int clearedConsentPrompts = 0;
  int sleepAlarms = 0;
  int collisionPrompts = 0;

  @override
  void Function()? onConsentTap;

  @override
  Future<void> ensureInitialized() async {}

  @override
  Future<bool> requestPermission() async => permissionGranted;

  @override
  Future<bool> launchedFromConsent() async => launchedFromConsentPrompt;

  @override
  Future<void> showConsentPrompt(ContextTriggerEvent event) async {
    consentPrompts.add(event);
  }

  @override
  Future<void> clearConsentPrompt() async {
    clearedConsentPrompts += 1;
  }

  @override
  Future<void> showSleepCycleAlarm(AcousticDetection detection) async {
    sleepAlarms += 1;
  }

  @override
  Future<void> showPossibleCollision() async {
    collisionPrompts += 1;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Models the one thing the production service cannot be asked to do on a
/// developer machine: die the way Android kills it.
class FakeBackgroundCaptureService implements BackgroundCaptureService {
  final PublishSubject<void> _taps = PublishSubject<void>();

  bool running = false;
  int startCalls = 0;
  int stopCalls = 0;
  bool pendingNotificationTap = false;

  /// Set to make the next `start()` report a failure string, as
  /// `_friendlyStartError` does for `ServiceTimeoutException`.
  String? failNextStartWith;

  @override
  Stream<void> get notificationTaps => _taps.stream;

  @override
  void init() {}

  @override
  Future<String?> start({
    BackgroundCaptureMode mode = BackgroundCaptureMode.recording,
  }) async {
    startCalls += 1;
    final failure = failNextStartWith;
    if (failure != null) {
      failNextStartWith = null;
      return failure;
    }
    running = mode.startsMicrophoneService;
    return null;
  }

  @override
  Future<void> stop() async {
    stopCalls += 1;
    running = false;
  }

  @override
  Future<bool> consumePendingNotificationTap() async {
    final pending = pendingNotificationTap;
    pendingNotificationTap = false;
    return pending;
  }

  @override
  Future<void> dispose() async {
    await _taps.close();
  }

  // ---- test drivers -------------------------------------------------------

  /// Android reclaims the microphone-typed foreground service. The production
  /// handler sends `foreground-stopped` to the main isolate, where nothing
  /// matches it -- so this deliberately notifies no one.
  void driveOsReclaim() {
    running = false;
  }

  void driveNotificationTap() => _taps.add(null);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeLocationService implements LocationService {
  GeoTag? tag;
  bool permitted = true;
  int tagRequests = 0;

  @override
  Future<bool> ensurePermission() async => permitted;

  @override
  Future<GeoTag?> currentTag() async {
    tagRequests += 1;
    return permitted ? tag : null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
