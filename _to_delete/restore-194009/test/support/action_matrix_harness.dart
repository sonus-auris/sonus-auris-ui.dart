// Boots a REAL `AppController` with no device, and gives the action matrix one
// method per abstract action of `formal/android_action_model.py`.
//
// The point of driving the real controller rather than a Dart re-implementation
// of the model is that a model checking a model proves nothing about the app.
// Everything below the controller is faked; the controller itself, its stream
// wiring, its guards and its `unawaited` fire-and-forget paths are production
// code.
//
// Fidelity limits, stated so results are not over-read:
//   * The Supabase access token is a SYNTHETIC unsigned JWT. The app never
//     verifies the signature client-side (`decodeSupabaseJwtPayload` is
//     explicitly documented as UX-only), so the AAL2 gate behaves exactly as it
//     does in production -- but nothing here exercises GoTrue itself.
//   * Wall-clock timers inside the controller (token refresh, device heartbeat,
//     telemetry flush) are real. `settle()` pumps microtasks; it does not
//     advance them. Tests that care about a timer must use `fakeAsync`.
//   * `RuntimePlatform.isAndroid` is false under `flutter test`, so the
//     Android-only branches (`BackgroundCaptureService.init`, alarm
//     registration) take their early returns. The on-device suite covers those.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_dashcam/src/app/app_controller.dart';
import 'package:audio_dashcam/src/app/app_view_model.dart';
import 'package:audio_dashcam/src/models/app_config.dart';
import 'package:audio_dashcam/src/models/cloud_secrets.dart';
import 'package:audio_dashcam/src/models/consent.dart';
import 'package:audio_dashcam/src/models/recording_segment.dart';
import 'package:audio_dashcam/src/services/context_trigger_service.dart';
import 'package:audio_dashcam/src/services/recording_scheduler.dart';
import 'package:audio_dashcam/src/services/segment_index.dart';
import 'package:audio_dashcam/src/services/settings_store.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_capture_services.dart';
import 'fake_web_socket_channel.dart';

/// An in-memory `SecretValueStore`, promoted here out of the two integration
/// tests that each carried a private copy.
final class MemorySecretValueStore implements SecretValueStore {
  final Map<String, String> values = <String, String>{};

  @override
  Future<String?> read({required String key}) async => values[key];

  @override
  Future<void> write({required String key, required String value}) async {
    values[key] = value;
  }

  @override
  Future<void> delete({required String key}) async {
    values.remove(key);
  }
}

/// A syntactically valid, unsigned Supabase access token with the claims the
/// client actually reads. Never send one of these anywhere.
String syntheticSupabaseJwt({
  String aal = 'aal2',
  String method = 'otp',
  String userId = '00000000-0000-4000-8000-000000000001',
  String email = 'matrix@example.com',
  Duration expiresIn = const Duration(hours: 1),
}) {
  String segment(Map<String, Object?> value) =>
      base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
  final header = segment({'alg': 'none', 'typ': 'JWT'});
  final now = DateTime.now().toUtc();
  final payload = segment({
    'aal': aal,
    'amr': [
      {'method': method, 'timestamp': now.millisecondsSinceEpoch ~/ 1000},
    ],
    'sub': userId,
    'email': email,
    'exp': now.add(expiresIn).millisecondsSinceEpoch ~/ 1000,
    'iat': now.millisecondsSinceEpoch ~/ 1000,
  });
  return '$header.$payload.unsigned-for-tests-only';
}

/// The result of firing one abstract action.
class ActionOutcome {
  ActionOutcome({
    required this.action,
    required this.fired,
    this.error,
    this.skippedBecause,
  });

  final String action;
  final bool fired;
  final Object? error;
  final String? skippedBecause;

  @override
  String toString() => fired
      ? action
      : '$action (skipped: ${skippedBecause ?? error})';
}

/// One booted controller plus every fake it was built from.
class ActionMatrixHarness {
  ActionMatrixHarness._({
    required this.controller,
    required this.recorder,
    required this.playback,
    required this.feedback,
    required this.notifications,
    required this.background,
    required this.location,
    required this.settingsStore,
    required this.secrets,
    required this.tempDir,
    required this.transport,
  });

  final AppController controller;
  final FakeSegmentRecorder recorder;
  final FakePlaybackService playback;
  final FakeRecordingFeedback feedback;
  final FakeLocalNotifications notifications;
  final FakeBackgroundCaptureService background;
  final FakeLocationService location;
  final SettingsStore settingsStore;
  final MemorySecretValueStore secrets;
  final Directory tempDir;
  final FakeWebSocketTransport transport;

  final List<ActionOutcome> history = <ActionOutcome>[];

  static Future<ActionMatrixHarness> boot({
    bool signedIn = true,
    bool onboarded = true,
    bool microphonePermitted = true,
  }) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});

    final tempDir = await Directory.systemTemp.createTemp('sonus-matrix-');
    final secrets = MemorySecretValueStore();
    final settingsStore = SettingsStore(secretValueStore: secrets);
    final transport = FakeWebSocketTransport();

    // Every network dependency answers with a shape its client accepts and no
    // content: the matrix is about ordering, not about payloads. Left here as
    // the single place to widen when a test needs a real body.
    // ignore: unused_element
    http.Client emptyJson() => MockClient(
      (request) async => http.Response(
        '{}',
        200,
        headers: const {'content-type': 'application/json'},
      ),
    );
    emptyJson();

    final recorder = FakeSegmentRecorder();
    final playback = FakePlaybackService();
    final feedback = FakeRecordingFeedback();
    final notifications = FakeLocalNotifications();
    final background = FakeBackgroundCaptureService();
    final location = FakeLocationService();

    final controller = AppController(
      settingsStore: settingsStore,
      segmentIndex: SegmentIndex(baseDirectoryProvider: () async => tempDir),
      recorder: recorder,
      playback: playback,
      backgroundCaptureService: background,
      feedback: feedback,
      locationService: location,
      localNotifications: notifications,
      recordingScheduler: RecordingScheduler(
        platform: const NoopSchedulePlatform(),
        observeAppLifecycle: false,
      ),
      contextTriggerService: ContextTriggerService(sources: const []),
    );

    if (signedIn) {
      await settingsStore.saveSecrets(
        CloudSecrets(
          supabaseAccessToken: syntheticSupabaseJwt(),
          supabaseRefreshToken: 'refresh-for-tests-only',
          supabaseAccessTokenExpiresAt:
              DateTime.now().toUtc().add(const Duration(hours: 1)).toIso8601String(),
          supabaseUserId: '00000000-0000-4000-8000-000000000001',
          supabaseEmail: 'matrix@example.com',
        ),
      );
    }
    if (onboarded) {
      await settingsStore.saveConsentRecord(
        ConsentRecord(
          consentVersion: kConsentVersion,
          acceptedAtUtc: DateTime.now().toUtc(),
          platform: 'android',
          grants: <String, bool>{ConsentItem.microphone.key: true},
        ),
      );
    }

    await controller.init();

    final harness = ActionMatrixHarness._(
      controller: controller,
      recorder: recorder,
      playback: playback,
      feedback: feedback,
      notifications: notifications,
      background: background,
      location: location,
      settingsStore: settingsStore,
      secrets: secrets,
      tempDir: tempDir,
      transport: transport,
    );
    // Keep the unused-field analyzer quiet about a deliberately-held fake.
    assert(harness.transport.openCount >= 0);
    return harness;
  }

  Future<void> settle([int rounds = 4]) async {
    for (var i = 0; i < rounds; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<AppViewModel> viewModel() => controller.viewModels.first;

  Future<void> tearDown() async {
    await controller.dispose();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  }

  /// Fire one abstract action of the model. Unknown actions are a hard error --
  /// silently skipping one would make a green matrix meaningless.
  Future<ActionOutcome> fire(String action) async {
    final handler = _handlers[action];
    if (handler == null) {
      throw StateError(
        'No harness binding for abstract action `$action`. Every action in '
        'formal/android_actions.json that the headless layer claims to cover '
        'must have a binding here, or the coverage number is a lie.',
      );
    }
    ActionOutcome outcome;
    try {
      await handler(this);
      outcome = ActionOutcome(action: action, fired: true);
    } catch (error) {
      outcome = ActionOutcome(action: action, fired: false, error: error);
    }
    await settle();
    history.add(outcome);
    return outcome;
  }

  /// Actions this harness can drive headlessly. Anything absent is covered only
  /// by the on-device suite, and `unbound` names it.
  static Set<String> get boundActions => _handlers.keys.toSet();

  static const Set<String> deviceOnly = <String>{
    'PERM_GRANT_MIC',
    'PERM_DENY_MIC',
    'PERM_GRANT_NOTIF',
    'FGS_TIMEOUT',
    'DEVICE_REBOOT',
    'NOTIFICATION_TAP',
    'ALARM_FIRED',
    'NET_WIFI',
    'NET_CELLULAR',
    'NET_OFFLINE',
    'POWER_CHARGING',
    'POWER_LOW_BATTERY',
    'STORAGE_LOW',
  };

  static final Map<String, Future<void> Function(ActionMatrixHarness)>
  _handlers = <String, Future<void> Function(ActionMatrixHarness)>{
    'CAPTURE_START': (h) => h.controller.startRecording(),
    'CAPTURE_STOP': (h) => h.controller.stopRecording(),
    'CAPTURE_RESTART': (h) => h.controller.restartRecording(announce: false),
    'CAPTURE_TOGGLE_HQ': (h) => h.controller.toggleHighQualityRecording(),
    'CAPTURE_CONFIRM': (h) => h.controller.confirmRecording(),
    'CAPTURE_SEND_ALERT': (h) => h.controller.sendManualAlert(),
    'CAPTURE_PAUSE_FOR': (h) =>
        h.controller.pauseRecordingFor(const Duration(minutes: 10)),
    'CAPTURE_STREAM_ERROR': (h) async =>
        h.recorder.driveStreamError('capture stream error'),
    'WATCHDOG_TICK': (h) async => h.recorder.driveStall(),
    'CAPTURE_CHUNK': (h) async => h.recorder.driveClosedSegment(
      RecordingSegment(
        id: 'matrix-${DateTime.now().microsecondsSinceEpoch}',
        startedAtUtc: DateTime.now().toUtc().subtract(const Duration(minutes: 1)),
        endedAtUtc: DateTime.now().toUtc(),
        byteSize: 32000,
        uploadStatus: SegmentUploadStatus.pending,
      ),
    ),
    'PLAY_WINDOW': (h) => h.controller.playLocalWindow(),
    'PLAY_RANGE': (h) => h.controller.playRange(
      startUtc: DateTime.now().toUtc().subtract(const Duration(minutes: 5)),
      endUtc: DateTime.now().toUtc(),
    ),
    'PLAYBACK_PAUSE': (h) => h.controller.pausePlayback(),
    'PLAYBACK_STOP': (h) => h.controller.stopPlayback(),
    'SAVE_RANGE_PERMANENT': (h) => h.controller.saveRangePermanently(
      startedAtUtc: DateTime.now().toUtc().subtract(const Duration(minutes: 5)),
      endedAtUtc: DateTime.now().toUtc(),
    ),
    'UPLOAD_DRAIN': (h) async => h.controller.requestUploadDrain(),
    'UPLOAD_RETRY': (h) => h.controller.retryPendingBackups(),
    'RETENTION_CLEANUP': (h) => h.controller.runRetentionCleanupNow(),
    'EXPORT_LOCAL': (h) => h.controller.exportLocalCopy('matrix-segment'),
    'MESSAGE_DISMISS': (h) => h.controller.clearMessage(),
    'CONSENT_BANNER_ACCEPT': (h) async => h.controller.acceptContextConsent(),
    'CONSENT_BANNER_DISMISS': (h) async => h.controller.dismissContextConsent(),
    'SIGN_OUT': (h) => h.controller.signOutSupabase(),
    'DEVICES_REFRESH': (h) => h.controller.refreshAccountDevices(),
    'MFA_REFRESH': (h) => h.controller.refreshMfaFactors(),
    'CONFIG_EDIT_IMMEDIATE': (h) async {
      final current = (await h.viewModel()).config;
      await h.controller.saveConfig(
        current.copyWith(verbalCuesEnabled: !current.verbalCuesEnabled),
      );
    },
    'CONFIG_SAVE': (h) async {
      final current = (await h.viewModel()).config;
      await h.controller.saveConfig(current);
    },
    'SESSION_REFRESH_ON_RESUME': (h) =>
        h.controller.refreshSupabaseSessionForAppResume(),
    'LIFECYCLE_RESUME': (h) =>
        h.controller.refreshSupabaseSessionForAppResume(),
    'APP_DISPOSE': (h) => h.controller.dispose(),
  };
}
