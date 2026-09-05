// Central app orchestrator: owns every service and drives the capture/encrypt/upload/analysis lifecycle, exposing app state to the UI.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show FlutterErrorDetails, ValueListenable, ValueNotifier;
import 'package:flutter/widgets.dart' show WidgetsBinding, AppLifecycleState;
import 'package:app_links/app_links.dart';
import 'package:in_app_purchase/in_app_purchase.dart' show ProductDetails;
import 'package:permission_handler/permission_handler.dart';
import 'package:record/record.dart' show InputDevice;
import 'package:rxdart/rxdart.dart';
import 'package:sonus_auris_interfaces/sonus_auris_interfaces.dart'
    as interfaces;
import 'package:uuid/uuid.dart';

import '../models/account_status.dart';
import '../models/acoustic_detection.dart';
import '../models/audio_trigger_event.dart';
import '../models/app_config.dart';
import '../models/client_telemetry_event.dart';
import '../models/cloud_provider.dart';
import '../models/context_trigger.dart';
import '../models/cloud_secrets.dart';
import '../models/consent.dart';
import '../models/playback_snapshot.dart';
import '../models/pending_supabase_auth.dart';
import '../models/recorder_snapshot.dart';
import '../models/cloud_connection.dart';
import '../models/recording_schedule.dart';
import '../models/recording_segment.dart';
import '../models/sleep_cycle_profile.dart';
import '../models/supabase_mfa.dart';
import '../models/supabase_session.dart';
import '../models/transfer_gate_status.dart';
import '../models/voice_recognition_snapshot.dart';
import '../services/background_capture_service.dart';
import '../services/account_group_service.dart';
import '../services/billing_service.dart';
import '../services/collision_sensor_service.dart';
import '../services/cloud_oauth_flow.dart';
import '../services/device_registry.dart';
import '../services/entitlements_service.dart';
import '../services/crypto/flutter_secure_key_store.dart';
import '../services/crypto/key_manager.dart';
import '../services/crypto/segment_encryptor.dart';
import '../services/icloud_sync_service.dart';
import '../services/location_service.dart';
import '../services/local_export_service.dart';
import '../services/diagnostic_log.dart';
import '../services/context_trigger_service.dart';
import '../services/context_trigger_sources.dart';
import '../services/local_notifications_service.dart';
import '../services/playback_service.dart';
import '../services/power_network_gate.dart';
import '../services/recording_feedback.dart';
import '../services/recording_scheduler.dart';
import '../services/recording_schedule_platform.dart';
import '../services/rust_device_presence_client.dart';
import '../services/spectral_sidecar.dart';
import '../services/s3_storage_client.dart';
import '../services/device_storage_info.dart';
import '../services/segment_index.dart';
import '../services/segment_recorder.dart';
import '../services/settings_store.dart';
import '../services/sleep_sensor_service.dart';
import '../services/sleep_signal_model.dart';
import '../services/shazam_client.dart';
import '../services/memory_publisher.dart';
import '../services/day_of_life_archiver.dart';
import '../services/music_oauth_service.dart';
import '../services/oauth_browser.dart';
import '../services/sound_recorder_backend_client.dart';
import '../services/speech_to_text_client.dart';
import '../services/on_device_speech_client.dart';
import '../services/ores_telemetry_bridge.dart';
import '../services/supabase_auth_client.dart';
import '../services/supabase_device_presence_client.dart';
import '../services/supabase_rest_client.dart';
import '../services/supabase_telemetry_realtime_client.dart';
import '../services/acoustic/spectral_features.dart';
import '../services/voice/handlers/recording_command_handler.dart';
import '../services/voice/voice_command_dispatcher.dart';
import '../services/voice/voice_command_parser.dart';
import '../services/voice_id/voice_profile_service.dart';
import '../services/voice_id/voice_challenge_recorder.dart';
import '../services/voice_id/voice_unlock_service.dart';
import '../retention/local_retention_policy.dart';
import '../platform/runtime_platform.dart';
import 'authenticated_capture_policy.dart';
import 'app_view_model.dart';
import 'capture_lifecycle_machine.dart';
import 'mfa_gate_controller.dart';
import 'session_reauthentication_policy.dart';

/// Consent string recorded against the device on registration. Bump when the
/// recording/privacy disclosure shown to the user materially changes. Bumping
/// this also re-triggers the onboarding consent flow.
const String kConsentVersion = 'audio-dashcam-consent-v2';

/// App-level Supabase project, injected at build time so the onboarding
/// login/sign-up works out of the box:
/// `--dart-define=SONUS_SUPABASE_URL=…`
/// `--dart-define=SONUS_SUPABASE_ANON_KEY=…`.
/// Both are public client values (the anon key is safe to embed); the
/// service_role key must never reach the device. When unset, the user can still
/// configure their own Supabase project in the Configure tab.
const String kDefaultSupabaseUrl = AppConfig.defaultSupabaseUrl;
const String kDefaultSupabaseAnonKey = AppConfig.defaultSupabaseAnonKey;

/// Return URL retained for legacy Supabase PKCE callbacks. Add this URL (or the
/// build-time override) to the project's Supabase Auth redirect allow-list.
const String kSupabaseAuthRedirectUrl = String.fromEnvironment(
  'SONUS_SUPABASE_AUTH_REDIRECT_URL',
  defaultValue: 'sonusauris://auth/callback',
);

enum _MfaGateDecision { enroll, challenge, authorized }

class _CaptureEffectFailure implements Exception {
  const _CaptureEffectFailure(this.message, {required this.retryable});

  final String message;
  final bool retryable;

  @override
  String toString() => message;
}

class AppController implements MfaGateController {
  factory AppController({
    SettingsStore? settingsStore,
    SegmentIndex? segmentIndex,
    SegmentRecorder? recorder,
    PlaybackService? playback,
    BackgroundCaptureService? backgroundCaptureService,
    S3StorageClient? s3StorageClient,
    SoundRecorderBackendClient? backendClient,
    SupabaseAuthClient? authClient,
    IcloudSyncService? icloudSyncService,
    DiagnosticLog? diagnosticLog,
    RecordingFeedback? feedback,
    LocationService? locationService,
    LocalExportService? localExportService,
    PowerNetworkGate? powerNetworkGate,
    SupabaseRestClient? supabaseRestClient,
    DeviceRegistry? deviceRegistry,
    EntitlementsService? entitlementsService,
    BillingService? billingService,
    SupabaseTelemetryRealtimeClient? telemetryRealtimeClient,
    SupabaseDevicePresenceClient? devicePresenceClient,
    AccountGroupService? accountGroupService,
    RustDevicePresenceClient? rustDevicePresenceClient,
    ShazamClient? shazamClient,
    MemoryPublisher? memoryPublisher,
    DayOfLifeArchiver? dayOfLifeArchiver,
    MusicOAuthService? musicOAuthService,
    OAuthBrowser? oauthBrowser,
    SpeechToTextClient? speechToTextClient,
    OnDeviceSpeechClient? onDeviceSpeechClient,
    SleepSensorService? sleepSensorService,
    RecordingScheduler? recordingScheduler,
    LocalNotificationsService? localNotifications,
    ContextTriggerService? contextTriggerService,
    CollisionSensorService? collisionSensorService,
    VoiceChallengeRecorder? voiceChallengeRecorder,
  }) {
    final effectiveSegmentIndex = segmentIndex ?? SegmentIndex();
    final effectiveDiagnostics = diagnosticLog ?? DiagnosticLog();
    // One notifications instance for both schedule reminders and consent prompts
    // so there is a single tap-response handler.
    final notifications =
        localNotifications ??
        LocalNotificationsService(diagnostics: effectiveDiagnostics);
    // One device-bound encryptor shared by every cloud path, so audio is sealed
    // on-device before upload and only ever opened locally. The master key lives
    // in the Keychain/Keystore via FlutterSecureKeyStore.
    final encryptor = SegmentEncryptor(
      keyManager: KeyManager(store: FlutterSecureKeyStore()),
    );
    return AppController._(
      settingsStore: settingsStore ?? SettingsStore(),
      segmentIndex: effectiveSegmentIndex,
      recorder:
          recorder ?? SegmentRecorder(segmentIndex: effectiveSegmentIndex),
      playback: playback ?? PlaybackService(),
      backgroundCaptureService:
          backgroundCaptureService ??
          BackgroundCaptureService(diagnostics: effectiveDiagnostics),
      s3StorageClient: s3StorageClient ?? S3StorageClient(encryptor: encryptor),
      backendClient:
          backendClient ?? SoundRecorderBackendClient(encryptor: encryptor),
      authClient: authClient ?? SupabaseAuthClient(),
      icloudSyncService:
          icloudSyncService ?? IcloudSyncService(encryptor: encryptor),
      diagnostics: effectiveDiagnostics,
      feedback: feedback ?? RecordingFeedback(),
      locationService: locationService ?? LocationService(),
      localExportService: localExportService ?? LocalExportService(),
      powerNetworkGate: powerNetworkGate ?? PowerNetworkGate(),
      supabaseRestClient: supabaseRestClient ?? SupabaseRestClient(),
      deviceRegistry: deviceRegistry ?? DeviceRegistry(),
      entitlements: entitlementsService ?? EntitlementsService(),
      billing: billingService ?? BillingService(),
      telemetryRealtimeClient:
          telemetryRealtimeClient ?? SupabaseTelemetryRealtimeClient(),
      devicePresenceClient:
          devicePresenceClient ?? SupabaseDevicePresenceClient(),
      accountGroupService: accountGroupService ?? AccountGroupService(),
      rustDevicePresenceClient:
          rustDevicePresenceClient ?? RustDevicePresenceClient(),
      shazamClient: shazamClient ?? ShazamClient(),
      memoryPublisher: memoryPublisher ?? MemoryPublisher(),
      dayOfLifeArchiver: dayOfLifeArchiver ?? DayOfLifeArchiver(),
      musicOAuthService: musicOAuthService ?? MusicOAuthService(),
      oauthBrowser: oauthBrowser ?? const FlutterWebAuthBrowser(),
      speechToTextClient: speechToTextClient ?? SpeechToTextClient(),
      onDeviceSpeechClient: onDeviceSpeechClient ?? OnDeviceSpeechClient(),
      sleepSensorService: sleepSensorService ?? SleepSensorService(),
      scheduler:
          recordingScheduler ??
          RecordingScheduler(
            diagnostics: effectiveDiagnostics,
            platform: PluginSchedulePlatform(
              notifications: notifications,
              diagnostics: effectiveDiagnostics,
            ),
          ),
      localNotifications: notifications,
      collisionSensors: collisionSensorService ?? CollisionSensorService(),
      voiceChallengeRecorder:
          voiceChallengeRecorder ?? VoiceChallengeRecorder(),
      contextTriggers:
          contextTriggerService ??
          ContextTriggerService(
            sources: defaultContextTriggerSources(),
            diagnostics: effectiveDiagnostics,
          ),
    );
  }

  AppController._({
    required this._settingsStore,
    required this._segmentIndex,
    required this._recorder,
    required this._playback,
    required this._backgroundCaptureService,
    required this._s3StorageClient,
    required this._backendClient,
    required this._authClient,
    required this._icloudSyncService,
    required this._diagnostics,
    required this._feedback,
    required this._locationService,
    required this._localExportService,
    required this._powerNetworkGate,
    required this._supabaseRestClient,
    required this._deviceRegistry,
    required this._entitlements,
    required this._billing,
    required this._telemetryRealtimeClient,
    required this._devicePresenceClient,
    required this._accountGroupService,
    required this._rustDevicePresenceClient,
    required this._shazamClient,
    required this._memoryPublisher,
    required this._dayOfLifeArchiver,
    required this._musicOAuthService,
    required this._oauthBrowser,
    required this._speechToTextClient,
    required this._onDeviceSpeechClient,
    required this._sleepSensorService,
    required this._scheduler,
    required this._localNotifications,
    required this._contextTriggers,
    required this._collisionSensors,
    required this._voiceChallengeRecorder,
  }) {
    _scheduler.onTransition = _onScheduleTransition;
    _contextTriggers.onTrigger = _onContextTrigger;
    _localNotifications.onConsentTap = acceptContextConsent;
    // Store purchases resolve asynchronously; give billing fresh config/secrets
    // and a way to refresh entitlements after the backend verifies a receipt.
    _billing
      ..configProvider = (() => _config.valueOrNull ?? AppConfig(deviceId: ''))
      ..secretsProvider = (() => _secrets.valueOrNull ?? const CloudSecrets())
      ..onLog = ((message, {bool isError = false}) {
        _diagnostics.add(message);
        if (isError) {
          _message.add(message);
        }
      })
      ..onEntitlementsShouldRefresh = _refreshEntitlementsAndDeviceGate
      ..start();
    // Pre-combine the upload flag and transfer-gate status into one record so
    // both ride a single slot of the (max-arity-9) combineLatest below.
    final uploadStatus =
        Rx.combineLatest2<
          bool,
          TransferGateStatus,
          ({bool isUploading, TransferGateStatus transfer})
        >(
          _isUploading,
          _transfer,
          (isUploading, transfer) =>
              (isUploading: isUploading, transfer: transfer),
        );
    // Fold account security into this slot too so an AAL1 token can never make
    // the UI look fully signed in between the first factor and mandatory MFA.
    // (combineLatest is at its max arity of 9 below).
    final messageAndDetections =
        Rx.combineLatest5<
          String?,
          List<AcousticDetection>,
          ConsentRequest?,
          AccountStatus,
          VoiceRecognitionSnapshot,
          ({
            String? message,
            List<AcousticDetection> detections,
            ConsentRequest? consentRequest,
            AccountStatus accountStatus,
            VoiceRecognitionSnapshot voiceRecognition,
          })
        >(
          _message,
          _detectionsList,
          _consentRequest,
          _accountStatus,
          _voiceRecognition,
          (
            message,
            detections,
            consentRequest,
            accountStatus,
            voiceRecognition,
          ) => (
            message: message,
            detections: detections,
            consentRequest: consentRequest,
            accountStatus: accountStatus,
            voiceRecognition: voiceRecognition,
          ),
        );
    // Fold the init + starting flags into one slot (combineLatest is at its max
    // arity of 9 below).
    final lifecycle =
        Rx.combineLatest3<
          bool,
          bool,
          CaptureLifecycleSnapshot,
          ({
            bool isInitializing,
            bool isStarting,
            CaptureLifecycleSnapshot capture,
          })
        >(
          _isInitializing,
          _isStarting,
          _captureLifecycle,
          (isInitializing, isStarting, capture) => (
            isInitializing: isInitializing,
            isStarting: isStarting,
            capture: capture,
          ),
        );
    _viewModels =
        Rx.combineLatest9<
              AppConfig,
              CloudSecrets,
              List<RecordingSegment>,
              RecorderSnapshot,
              PlaybackSnapshot,
              List<String>,
              ({
                bool isInitializing,
                bool isStarting,
                CaptureLifecycleSnapshot capture,
              }),
              ({bool isUploading, TransferGateStatus transfer}),
              ({
                String? message,
                List<AcousticDetection> detections,
                ConsentRequest? consentRequest,
                AccountStatus accountStatus,
                VoiceRecognitionSnapshot voiceRecognition,
              }),
              AppViewModel
            >(
              _config,
              _secrets,
              _segments,
              _recorder.snapshots,
              _playback.snapshots,
              _diagnostics.entries,
              lifecycle,
              uploadStatus,
              messageAndDetections,
              (
                config,
                secrets,
                segments,
                recorder,
                playback,
                diagnosticEntries,
                lifecycleState,
                uploadState,
                messageState,
              ) {
                return AppViewModel(
                  config: config,
                  secrets: secrets,
                  segments: segments,
                  recorder: recorder,
                  playback: playback,
                  diagnosticEntries: diagnosticEntries,
                  isInitializing: lifecycleState.isInitializing,
                  isStarting: lifecycleState.isStarting,
                  captureLifecycle: lifecycleState.capture,
                  isUploading: uploadState.isUploading,
                  transferStatus: uploadState.transfer,
                  message: messageState.message,
                  detections: messageState.detections,
                  consentRequest: messageState.consentRequest,
                  accountStatus: messageState.accountStatus,
                  voiceRecognition: messageState.voiceRecognition,
                );
              },
            )
            .shareReplay(maxSize: 1);
  }

  final SettingsStore _settingsStore;
  final SegmentIndex _segmentIndex;
  final SegmentRecorder _recorder;
  final PlaybackService _playback;
  final BackgroundCaptureService _backgroundCaptureService;
  final S3StorageClient _s3StorageClient;
  final SoundRecorderBackendClient _backendClient;
  final SupabaseAuthClient _authClient;
  final IcloudSyncService _icloudSyncService;
  final DiagnosticLog _diagnostics;
  final RecordingFeedback _feedback;
  final LocationService _locationService;
  final LocalExportService _localExportService;
  final PowerNetworkGate _powerNetworkGate;
  final SupabaseRestClient _supabaseRestClient;
  final SupabaseTelemetryRealtimeClient _telemetryRealtimeClient;
  final SupabaseDevicePresenceClient _devicePresenceClient;
  final AccountGroupService _accountGroupService;
  final RustDevicePresenceClient _rustDevicePresenceClient;
  final VoiceChallengeRecorder _voiceChallengeRecorder;

  /// Owner-scoped registry of this account's installs in the Supabase `devices`
  /// table — the source the web/desktop console reads to list and control
  /// devices. Distinct from the backend device-token registration above.
  final DeviceRegistry _deviceRegistry;

  /// Reads the account's plan/device-limit from the Supabase `entitlements`
  /// row (read-only via RLS; billing processors write it server-side).
  final EntitlementsService _entitlements;

  /// Store-compliant in-app purchase for Sonus Auris Plus (Android/Play,
  /// iOS/App Store). No-ops off those platforms; never self-grants.
  final BillingService _billing;

  /// Free-disk-space probe backing the "space permitting" retention floor.
  /// Field (not constructor-injected) so tests can swap in a fake.
  DeviceStorageInfo deviceStorageInfo = DeviceStorageInfo();

  /// On-device "Knows your voice" store: up to five enrolled voice samples
  /// plus their FFT/MFCC fingerprints. Field so tests can swap in a fake.
  VoiceProfileService voiceProfiles = VoiceProfileService();

  late final VoiceUnlockService voiceUnlock = VoiceUnlockService(
    voiceProfiles: voiceProfiles,
    speechClient: _onDeviceSpeechClient,
  );

  /// Hands-free command pipeline (transcript → intent → recorder control),
  /// wired to this controller's transport and spoken back through TTS.
  late final VoiceCommandDispatcher _voiceCommands = VoiceCommandDispatcher(
    recorderControl: RecorderControl(
      start: () => startRecording(),
      stop: stopRecording,
      isRecording: () => _recorder.isRecording,
      pauseFor: pauseRecordingFor,
      isPaused: () => isRecordingPaused,
    ),
    speak: (phrase) => _feedback.say(phrase),
  );

  Timer? _pauseResumeTimer;
  DateTime? _pauseResumeAtUtc;
  Timer? _phraseQualityTimer;
  int? _phraseRestoreSampleRate;
  bool _phraseChangedSampleRate = false;

  /// True while capture is voice/user-paused awaiting the auto-resume.
  bool get isRecordingPaused =>
      _captureLifecycle.value.phase == CapturePhase.paused;

  /// When the current pause will auto-resume (null when not paused).
  DateTime? get pauseResumeAtUtc => _pauseResumeAtUtc;

  /// Keep at least this much free on the segments volume. The rolling window
  /// advertises "the last 100 hours, space permitting" — when the device runs
  /// low, the oldest uploaded/saved local copies are dropped first.
  static const int minFreeDiskBytes = 2 * 1024 * 1024 * 1024;

  /// The onboarding consent the user accepted (null until first onboarding).
  ConsentRecord? _consentRecord;
  ConsentRecord? get consentRecord => _consentRecord;

  final ValueNotifier<bool> _onboardingComplete = ValueNotifier<bool>(false);

  /// Whether onboarding (consent for the current [kConsentVersion]) is done.
  /// The app root watches this to gate the onboarding flow vs. the main UI.
  ValueListenable<bool> get onboardingComplete => _onboardingComplete;

  /// A recording-capable consent record is required regardless of the entry
  /// point. This protects desktop/autostart and scheduled starts as well as
  /// the mobile onboarding UI.
  bool get hasValidRecordingConsent =>
      _onboardingComplete.value && _hasValidConsent(_consentRecord);
  final ShazamClient _shazamClient;
  final MemoryPublisher _memoryPublisher;
  final DayOfLifeArchiver _dayOfLifeArchiver;
  final MusicOAuthService _musicOAuthService;
  final OAuthBrowser _oauthBrowser;
  DateTime? _lastSeenLocalDay;
  DateTime? _lastArchivedDay;
  bool _archiveCaughtUp = false;
  final SpeechToTextClient _speechToTextClient;
  final OnDeviceSpeechClient _onDeviceSpeechClient;
  final SleepSensorService _sleepSensorService;
  final RecordingScheduler _scheduler;
  final LocalNotificationsService _localNotifications;
  final ContextTriggerService _contextTriggers;
  final CollisionSensorService _collisionSensors;
  bool _musicRecognitionInFlight = false;
  DateTime? _lastMusicRecognitionAttemptUtc;
  bool _speechScanInFlight = false;
  static const Duration _musicRecognitionCooldown = Duration(seconds: 30);

  /// True when the *current* recording session was started by the schedule (not
  /// by the user). A schedule-driven stop only stops a schedule-started session,
  /// so it never kills a recording the user began manually — and vice-versa.
  bool _scheduleStartedRecording = false;

  /// When the last context-trigger consent prompt was raised, to honor the
  /// per-event cooldown so a flurry of events doesn't nag repeatedly.
  DateTime? _lastConsentPromptAt;
  Future<void>? _deviceRegistrationInFlight;
  Future<void>? _supabaseRefreshInFlight;
  Future<void>? _supabaseDeviceSyncInFlight;
  Timer? _supabaseRefreshTimer;
  Timer? _deviceHeartbeatTimer;
  Future<void>? _icloudSyncInFlight;
  StreamSubscription<void>? _transferConditionsSubscription;
  String? _lastReportedTransferSignature;
  DateTime? _lastTransferReportAt;
  String? _pendingAccountInviteToken;
  SleepCycleProfile _sleepCycleProfile = const SleepCycleProfile();
  static const SleepProbabilityModel _sleepProbabilityModel =
      SleepProbabilityModel();

  /// While paused, the device re-affirms its state to the backend at least this
  /// often so the server-side pause lease (which the cloud-copy drain honors)
  /// stays fresh. Must be comfortably shorter than the backend lease window.
  static const Duration _transferReaffirmInterval = Duration(minutes: 5);

  final BehaviorSubject<AppConfig> _config = BehaviorSubject();
  final BehaviorSubject<CloudSecrets> _secrets = BehaviorSubject();
  final BehaviorSubject<List<RecordingSegment>> _segments =
      BehaviorSubject.seeded(const []);
  final BehaviorSubject<bool> _isInitializing = BehaviorSubject.seeded(true);

  /// True while [startRecording] is in flight (permission prompts loading, mic
  /// stream opening) so the UI can show a spinner instead of a frozen button.
  final BehaviorSubject<bool> _isStarting = BehaviorSubject.seeded(false);
  final BehaviorSubject<CaptureLifecycleSnapshot> _captureLifecycle =
      BehaviorSubject.seeded(const CaptureLifecycleSnapshot.initial());

  /// Serializes platform effects while the state machine continues accepting
  /// newer intent. A completion from an older queued effect is therefore stale
  /// by construction and cannot overwrite the newer transition.
  Future<void> _captureEffectTail = Future<void>.value();
  final BehaviorSubject<bool> _isUploading = BehaviorSubject.seeded(false);
  final BehaviorSubject<TransferGateStatus> _transfer = BehaviorSubject.seeded(
    const TransferGateStatus.unknown(),
  );
  final BehaviorSubject<String?> _message = BehaviorSubject.seeded(null);
  final BehaviorSubject<List<AcousticDetection>> _detectionsList =
      BehaviorSubject.seeded(const []);
  final BehaviorSubject<ConsentRequest?> _consentRequest =
      BehaviorSubject.seeded(null);
  final BehaviorSubject<VoiceRecognitionSnapshot> _voiceRecognition =
      BehaviorSubject.seeded(const VoiceRecognitionSnapshot());
  final PublishSubject<void> _uploadRequests = PublishSubject();

  /// Newest-first rolling window of acoustic detections kept for the UI.
  static const int _maxDetectionsKept = 100;

  late final Stream<AppViewModel> _viewModels;
  StreamSubscription<void>? _closedSegmentsSubscription;
  StreamSubscription<dynamic>? _triggerSubscription;
  StreamSubscription<CollisionEvent>? _collisionSubscription;
  StreamSubscription<dynamic>? _detectionsSubscription;
  StreamSubscription<dynamic>? _uploadSubscription;
  StreamSubscription<String>? _resumeRequestsSubscription;
  StreamSubscription<DiagnosticEntry>? _diagnosticTelemetrySubscription;
  StreamSubscription<Uri>? _authLinkSubscription;
  StreamSubscription<DevicePresenceSnapshot>? _devicePresenceSubscription;
  StreamSubscription<RustPresenceSnapshot>? _rustPresenceSubscription;
  bool _authCallbackInProgress = false;
  DevicePresenceSnapshot _latestSupabasePresence =
      const DevicePresenceSnapshot();
  RustPresenceSnapshot _latestRustPresence = const RustPresenceSnapshot();

  static const Duration _deviceHeartbeatInterval = Duration(minutes: 10);

  // Auto-resume execution guard. User/schedule intent lives only in the
  // authoritative capture lifecycle snapshot; it is not duplicated here.
  bool _autoResuming = false;
  late AuthenticatedCapturePolicy _captureAuthPolicy;
  final List<DateTime> _recentAutoResumes = [];
  static const int _maxAutoResumesPerMinute = 4;
  BackendUploadSession? _backendSession;
  String? _backendSessionKey;
  String? _backendCaptureSessionId;
  final List<AudioTriggerEvent> _pendingAlertEvents = [];
  final List<ClientTelemetryEvent> _pendingTelemetry = [];
  Timer? _telemetryFlushTimer;
  bool _telemetryFlushInFlight = false;
  int _telemetryFailureCount = 0;
  int _supabaseRefreshFailureCount = 0;
  static const int _maxPendingTelemetry = 100;
  static const int _telemetryBatchSize = 20;
  final String _telemetrySessionId = const Uuid().v4();
  final Random _telemetryJitter = Random.secure();
  late final OresTelemetryBridge _oresTelemetryBridge = OresTelemetryBridge(
    sessionId: _telemetrySessionId,
    platform: _telemetryPlatform(),
    sendBatch: _enqueueOresTelemetry,
  );

  /// Writes the time-aligned FFT feature sidecar next to each finalized segment.
  final SpectralSidecar _spectralSidecar = SpectralSidecar();

  Stream<AppViewModel> get viewModels => _viewModels;

  /// Every non-null user-facing result in emission order. The view model keeps
  /// the newest value for the persistent inline banner, while this event stream
  /// lets the UI queue SnackBars so a fast follow-up message cannot erase the
  /// real error before a user sees it (especially in landscape).
  Stream<String> get messageEvents => _message.stream
      .where((message) => message != null && message.trim().isNotEmpty)
      .cast<String>();

  Stream<void> get captureNotificationTaps =>
      _backgroundCaptureService.notificationTaps;

  Future<bool> consumePendingCaptureNotificationTap() =>
      _backgroundCaptureService.consumePendingNotificationTap();

  /// Account-level cloud state (pending MFA challenge, this device's revoked
  /// state, plan / device-limit gate). Kept out of [AppViewModel] because its
  /// combineLatest is already at max arity; UI listens to this separately.
  final BehaviorSubject<AccountStatus> _accountStatus = BehaviorSubject.seeded(
    const AccountStatus(),
  );

  @override
  Stream<AccountStatus> get accountStatus => _accountStatus;

  @override
  AccountStatus get accountStatusValue => _accountStatus.value;

  /// Most recent user-facing operation result. Focused flows such as the MFA
  /// gate use this to preserve the exact Supabase error when legacy controller
  /// methods return a nullable result for compatibility with other screens.
  @override
  String? get latestMessage => _message.valueOrNull;

  final BehaviorSubject<List<interfaces.DeviceRecord>> _accountDevices =
      BehaviorSubject.seeded(const <interfaces.DeviceRecord>[]);
  final BehaviorSubject<DevicePresenceSnapshot> _devicePresence =
      BehaviorSubject.seeded(const DevicePresenceSnapshot());
  final BehaviorSubject<AccountGroupSnapshot?> _accountGroup =
      BehaviorSubject.seeded(null);
  String _accountGroupId = '';

  Stream<List<interfaces.DeviceRecord>> get accountDevices => _accountDevices;
  List<interfaces.DeviceRecord> get accountDevicesValue =>
      _accountDevices.value;
  Stream<DevicePresenceSnapshot> get devicePresence => _devicePresence;
  DevicePresenceSnapshot get devicePresenceValue => _devicePresence.value;
  Stream<AccountGroupSnapshot?> get accountGroup => _accountGroup;
  AccountGroupSnapshot? get accountGroupValue => _accountGroup.valueOrNull;

  Future<void> init() async {
    _diagnostics.add('App controller init started.');
    _diagnosticTelemetrySubscription = _diagnostics.events.listen(
      _queueDiagnosticTelemetry,
      onError: (_) {},
    );
    _devicePresenceSubscription = _devicePresenceClient.snapshots.listen(
      (snapshot) {
        _latestSupabasePresence = snapshot;
        _emitCombinedDevicePresence();
      },
      onError: (Object error) {
        _diagnostics.add('Device presence stream error: $error');
      },
    );
    _rustPresenceSubscription = _rustDevicePresenceClient.snapshots.listen(
      (snapshot) {
        _latestRustPresence = snapshot;
        _emitCombinedDevicePresence();
      },
      onError: (Object error) {
        _diagnostics.add('Rust device presence stream error: $error');
      },
    );
    _backgroundCaptureService.init();
    if (!RuntimePlatform.isWeb) {
      await voiceProfiles.load();
      await voiceUnlock.initialize();
    }
    final loadedConfig = await _settingsStore.loadConfig();
    _sleepCycleProfile = (await _settingsStore.loadSleepCycleProfile()).pruned(
      DateTime.now().toUtc(),
    );
    final sleepCycleSeeds = _sleepCycleProfile.observations.isEmpty
        ? loadedConfig.sleepCycleMinutesByIndex
        : _sleepCycleProfile.cycleMinuteSeeds();
    final config = _seedSupabaseDefaults(
      loadedConfig.copyWith(sleepCycleMinutesByIndex: sleepCycleSeeds),
    );
    // Persist if build-time Supabase defaults filled in previously-empty fields.
    if (config.supabaseUrl != loadedConfig.supabaseUrl ||
        config.supabaseAnonKey != loadedConfig.supabaseAnonKey) {
      await _settingsStore.saveConfig(config);
    }
    _consentRecord = await _settingsStore.loadConsentRecord();
    _onboardingComplete.value = _hasValidConsent(_consentRecord);
    final secrets = await _settingsStore.loadSecrets();
    _captureAuthPolicy = AuthenticatedCapturePolicy(
      accountRequired: config.hasSupabaseAuthConfig,
      signedIn: _hasAuthenticatedCaptureSession(secrets),
      resumePending: await _settingsStore.loadResumeCaptureAfterSignIn(),
      allowSignedOutRecording: await _settingsStore
          .loadAllowSignedOutRecording(),
    );
    final pendingAlerts = await _settingsStore.loadPendingAlerts();
    final pendingTelemetry = await _settingsStore.loadPendingTelemetry();
    // Browser builds are used for account setup and automated auth coverage.
    // The rolling audio index is intentionally native-only: it is backed by
    // dart:io files and path_provider has no application-support directory on
    // the web. Keep browser startup independent of that storage boundary.
    final recovered = RuntimePlatform.isWeb
        ? <RecordingSegment>[]
        : await _segmentIndex.recoverOrphanedLocalSegments(
            fallbackSegmentMinutes: config.segmentMinutes,
          );
    _pendingAlertEvents
      ..clear()
      ..addAll(pendingAlerts);
    _pendingTelemetry
      ..clear()
      ..addAll(pendingTelemetry.take(_maxPendingTelemetry));
    _feedback.enabled = config.verbalCuesEnabled;
    _config.add(config);
    final appLinks = AppLinks();
    _authLinkSubscription = appLinks.uriLinkStream.listen(
      (uri) => unawaited(handleIncomingAppLink(uri)),
      onError: (Object error) {
        _diagnostics.add('App-link stream error: $error');
      },
    );
    final initialAppLink = await appLinks.getInitialLink();
    _secrets.add(secrets);
    await _enforceSessionReauthenticationPolicy();
    if (initialAppLink != null) {
      unawaited(handleIncomingAppLink(initialAppLink));
    }
    _segments.add(recovered);
    _closedSegmentsSubscription = _recorder.closedSegments
        .asyncMap(_onSegmentClosed)
        .listen(
          (_) {},
          onError: (Object error) {
            _message.add('Failed to index a closed segment: $error');
          },
        );
    _triggerSubscription = _recorder.triggerEvents
        .asyncMap((event) => _sendAlertForEvent(event))
        .listen(
          (_) {},
          onError: (Object error) {
            _message.add('Audio alert failed: $error');
          },
        );
    // Handle detections without back-pressuring the (broadcast) source: a slow
    // Shazam/STT enrichment must not pause the stream and drop later detections.
    // _onDetection is self-contained and swallows its own errors.
    _detectionsSubscription = _recorder.detections.listen(
      (detection) => unawaited(_onDetection(detection)),
      onError: (Object error) {
        _diagnostics.add('Acoustic detection stream error: $error');
      },
    );
    // Auto-resume: restart capture when the recorder reports an interruption or
    // stall it could not recover from on its own (keeps overnight capture alive
    // across calls, alarms, Siri, media-services resets).
    _resumeRequestsSubscription = _recorder.resumeRequests.listen(
      (reason) => unawaited(_handleAutoResume(reason)),
      onError: (Object error) {
        _diagnostics.add('Auto-resume stream error: $error');
      },
    );
    _uploadSubscription = _uploadRequests
        .debounceTime(const Duration(milliseconds: 250))
        .exhaustMap((_) => Stream.fromFuture(_drainUploads()))
        .listen(
          (_) {},
          onError: (Object error) {
            _message.add('Upload queue failed: $error');
            _isUploading.add(false);
          },
        );
    // React to battery / connectivity changes: re-trigger the upload queue so
    // deferred segments catch up the moment conditions allow it again, and keep
    // the surfaced status fresh.
    _transferConditionsSubscription = _powerNetworkGate.changes.listen(
      (_) => unawaited(_onTransferConditionsChanged()),
      onError: (Object error) {
        _diagnostics.add('Transfer condition watch failed: $error');
      },
    );
    await _refreshTransferStatus();
    _isInitializing.add(false);
    _diagnostics.add('App controller init completed.');
    // Account recovery and cloud sync must never hold the local recorder UI at
    // its startup spinner. This is especially important when Supabase is
    // temporarily unavailable: local capture, schedules, playback, iCloud, and
    // direct S3/R2 remain useful while the account services retry in the
    // background.
    unawaited(_initializeRemoteAccountServices());
    if (RuntimePlatform.isWeb) {
      _diagnostics.add(
        'Browser account mode initialized; native recording services skipped.',
      );
      return;
    }
    requestUploadDrain();
    await _enforceRetention();
    // "Always-on": if the user enabled auto-start and no weekly schedule is
    // taking over consent windows, begin capturing on launch (including the
    // boot-triggered relaunch) without them pressing Start.
    if (!config.recordingSchedule.hasAnyWindows &&
        (config.autoStartCaptureEnabled ||
            _captureAuthPolicy.resumePending ||
            _captureAuthPolicy.allowsSignedOutRecording) &&
        _captureAuthPolicy.mayRecord &&
        !_recorder.isRecording &&
        _captureLifecycle.value.capabilities.canStart) {
      _diagnostics.add(
        _captureAuthPolicy.resumePending
            ? 'Resuming capture intent after authenticated startup.'
            : _captureAuthPolicy.allowsSignedOutRecording
            ? 'Resuming explicitly allowed signed-out capture.'
            : 'Auto-start capture is enabled; starting recording.',
      );
      await startRecording();
    }
    await _localNotifications.ensureInitialized();
    final launchedFromConsent = await _localNotifications.launchedFromConsent();
    // Register OS alarms/notifications for the recording schedule and reconcile
    // current capture against the schedule. On iOS this can continue through
    // lock/background once a real recording session is active; local
    // notifications remain reminders/relaunch affordances, not the only start
    // path.
    await _scheduler.sync(config.recordingSchedule);
    final pendingScheduleCommand = await _scheduler.drainPendingShouldRecord();
    if (pendingScheduleCommand != null) {
      _diagnostics.add(
        'Drained pending schedule command: '
        '${pendingScheduleCommand ? "start" : "stop"}.',
      );
    }
    await _syncScheduleForegroundService(config.recordingSchedule);
    await _reconcileWithSchedule(config.recordingSchedule);
    // Arm context triggers and honor a consent notification the user may have
    // tapped to launch the app.
    await _updateContextTriggers();
    if (launchedFromConsent) {
      _diagnostics.add('Launched from a consent notification.');
      acceptContextConsent();
    }
  }

  Future<void> _initializeRemoteAccountServices() async {
    _scheduleSupabaseTokenRefresh();
    _scheduleTelemetryFlush();
    try {
      await _ensureSupabaseReady();
      _connectTelemetryRealtime();
      await refreshAccountGroup();
      _connectDevicePresence();
      _scheduleDeviceHeartbeat();
      await _syncPortableSettingsFromSupabase();
      // If consent was captured before sign-in (or a previous sync failed),
      // push it now that a session may be available.
      await _maybeSyncConsent();
    } catch (error, stack) {
      _diagnostics.add(
        'Account services will retry in the background: $error',
        event: 'account_services_startup_error',
        stack: stack,
      );
    }
  }

  /// Called by [_scheduler] when an in-app timer reaches a window barrier.
  void _onScheduleTransition(bool _) {
    final config = _config.valueOrNull;
    if (config == null || !config.recordingSchedule.enabled) {
      return;
    }
    // The timer's captured transition may have raced a settings edit. Re-read
    // the authoritative current schedule and wall clock before changing capture.
    unawaited(_reconcileWithSchedule(config.recordingSchedule));
  }

  /// Brings capture in line with what the schedule says should be happening
  /// right now, without disturbing a session the user controls manually.
  Future<void> _reconcileWithSchedule(RecordingSchedule schedule) async {
    if (!schedule.enabled) {
      return;
    }
    await _applyScheduleState(schedule.isActiveAt(DateTime.now()));
  }

  Future<void> _applyScheduleState(bool shouldRecord) async {
    if (shouldRecord) {
      final capabilities = _captureLifecycle.value.capabilities;
      if (capabilities.canStart || capabilities.canRecover) {
        _diagnostics.add('Schedule window active; starting recording.');
        await startRecording(scheduleInitiated: true);
      }
    } else {
      // Only stop a session the schedule itself started — never a manual one.
      if (_captureLifecycle.value.capabilities.canStop &&
          _scheduleStartedRecording) {
        _diagnostics.add('Schedule window ended; stopping recording.');
        await stopRecording();
        _scheduleStartedRecording = false;
      }
      await _syncScheduleForegroundService(_config.value.recordingSchedule);
    }
    // The window/recording state just changed — re-arm context sources to match
    // (they run only inside an active window while idle).
    await _updateContextTriggers();
  }

  // --- Context triggers: wake & ask for consent on meaningful events --------

  /// Reconcile which context-trigger sensors run against the current config and
  /// schedule state. Sources run only while context triggers are enabled, the
  /// schedule is in an active window, and capture is idle (so BLE scanning etc.
  /// never runs needlessly).
  Future<void> _updateContextTriggers() async {
    final config = _config.valueOrNull;
    if (config == null) {
      return;
    }
    final schedule = config.recordingSchedule;
    final active =
        schedule.enabled &&
        schedule.isActiveAt(DateTime.now()) &&
        !_recorder.isRecording;
    await _contextTriggers.update(
      enabled: config.contextTriggersEnabled,
      kinds: config.contextTriggerKindSet,
      active: active,
    );
  }

  /// A context source fired. Raise a consent request only when armed, inside an
  /// active schedule window, idle, and past the cooldown.
  void _onContextTrigger(ContextTriggerEvent event) {
    final config = _config.valueOrNull;
    if (config == null || !config.contextTriggersEnabled) {
      return;
    }
    final schedule = config.recordingSchedule;
    if (!schedule.enabled || !schedule.isActiveAt(DateTime.now())) {
      return; // only ask inside a scheduled window
    }
    if (!_captureLifecycle.value.capabilities.canStart) {
      return; // only ask from the authoritative stopped state
    }
    if (_consentRequest.valueOrNull != null) {
      return; // a consent request is already awaiting the user's answer
    }
    final now = DateTime.now();
    final last = _lastConsentPromptAt;
    if (last != null &&
        now.difference(last).inSeconds < config.contextTriggerCooldownSeconds) {
      return; // honor the cooldown so a burst of events doesn't nag
    }
    _lastConsentPromptAt = now;
    _diagnostics.add('Context trigger consent prompt: ${event.description}');
    if (_isForeground) {
      // Surface an in-app "Start recording?" banner the user explicitly accepts.
      _consentRequest.add(ConsentRequest(event: event));
    } else {
      // Backgrounded but alive — ask via a tappable notification (the tap is the
      // consent). Killed-app events can't be observed, so nothing fires then.
      unawaited(_localNotifications.showConsentPrompt(event));
    }
  }

  bool get _isForeground {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  /// Accept a pending recording-consent request (in-app banner "Start" or a
  /// tapped notification): start recording if the gate still holds.
  void acceptContextConsent() {
    _consentRequest.add(null);
    unawaited(_localNotifications.clearConsentPrompt());
    final config = _config.valueOrNull;
    if (config == null || !_captureLifecycle.value.capabilities.canStart) {
      return;
    }
    final schedule = config.recordingSchedule;
    if (!schedule.enabled || !schedule.isActiveAt(DateTime.now())) {
      return; // window closed before the user responded
    }
    _diagnostics.add('Recording consent accepted; starting recording.');
    unawaited(startRecording(scheduleInitiated: true));
  }

  /// Dismiss the pending consent request without recording ("Not now").
  void dismissContextConsent() {
    _consentRequest.add(null);
    unawaited(_localNotifications.clearConsentPrompt());
  }

  Future<void> _onTransferConditionsChanged() async {
    final status = await _refreshTransferStatus();
    if (status.allowed) {
      // Conditions recovered — drain pending uploads and mirror to iCloud.
      requestUploadDrain();
      unawaited(syncIcloudBackups());
    }
  }

  /// Evaluates the current power/network gate against config, publishes the
  /// status for the UI, and reports transitions to the backend so server-managed
  /// copies stay consistent with the device's intent. Returns the status.
  Future<TransferGateStatus> _refreshTransferStatus() async {
    final config = _config.valueOrNull;
    if (config == null) {
      return _transfer.value;
    }
    final status = await _powerNetworkGate.evaluate(config);
    if (!_transfer.isClosed) {
      _transfer.add(status);
    }
    unawaited(_reportTransferState(config, status));
    return status;
  }

  /// Tells the backend whether this device is currently pausing transfers and
  /// why, so server-managed (Google Drive / OneDrive) copies are held while the
  /// device defers and resume together. De-duplicated to transitions only.
  Future<void> _reportTransferState(
    AppConfig config,
    TransferGateStatus status,
  ) async {
    final secrets = _secrets.valueOrNull;
    if (secrets == null || !_backendClient.canUseBackend(config, secrets)) {
      return;
    }
    final signature =
        '${status.isPaused}|${status.wireReason ?? ''}|'
        '${config.uploadNetworkPolicy.wireName}';
    final now = DateTime.now();
    final lastAt = _lastTransferReportAt;
    // Re-affirm a still-active pause periodically so the backend lease stays
    // fresh even when the gate decision itself hasn't changed.
    final needsReaffirm =
        status.isPaused &&
        (lastAt == null || now.difference(lastAt) >= _transferReaffirmInterval);
    if (signature == _lastReportedTransferSignature && !needsReaffirm) {
      return;
    }
    _lastReportedTransferSignature = signature;
    _lastTransferReportAt = now;
    final error = await _backendClient.reportTransferState(
      config: config,
      secrets: secrets,
      paused: status.isPaused,
      reason: status.wireReason,
      networkPolicy: config.uploadNetworkPolicy.wireName,
      batteryLevel: status.batteryLevel >= 0 ? status.batteryLevel : null,
      charging: status.isCharging,
    );
    if (error != null) {
      // Don't strand future reports on a transient failure.
      _lastReportedTransferSignature = null;
      _lastTransferReportAt = null;
      _diagnostics.add('Transfer-state report failed: $error');
    }
  }

  Future<void> saveConfig(AppConfig config) async {
    final previousConfig = _config.valueOrNull;
    final deviceRetentionHours = config.deviceRetentionHours
        .clamp(1, LocalRetentionPolicy.maxPlaintextRetentionHours)
        .toInt();
    final cloudRetentionHours = config.cloudRetentionHours.clamp(
      deviceRetentionHours,
      2000,
    );
    final useCase = AppConfig.supportedUseCases.contains(config.useCase)
        ? config.useCase
        : 'security';
    final normalized = config.copyWith(
      deviceRetentionHours: deviceRetentionHours,
      cloudRetentionHours: cloudRetentionHours,
      segmentMinutes: config.segmentMinutes.clamp(1, 60),
      overlapSeconds: config.overlapSeconds.clamp(0, 30),
      bitRate: config.bitRate.clamp(16000, 320000),
      sampleRate: config.sampleRate.clamp(8000, 48000),
      channels: config.channels.clamp(1, 2),
      backendBaseUrl: config.backendBaseUrl.trim(),
      s3Bucket: config.s3Bucket.trim(),
      s3Region: config.s3Region.trim(),
      s3Prefix: config.s3Prefix.trim(),
      s3Endpoint: config.s3Endpoint.trim(),
      useCase: useCase,
      micSensitivity: config.micSensitivity.clamp(0.25, 4.0),
      noiseTriggerSensitivity: config.noiseTriggerSensitivity.clamp(0.0, 1.0),
      bassGainDb: config.bassGainDb.clamp(-12.0, 12.0),
      midGainDb: config.midGainDb.clamp(-12.0, 12.0),
      trebleGainDb: config.trebleGainDb.clamp(-12.0, 12.0),
      lowBatteryThresholdPercent: config.lowBatteryThresholdPercent.clamp(
        1,
        100,
      ),
      analysisActivationDb: config.analysisActivationDb.clamp(-90.0, 0.0),
      analysisSustainSeconds: config.analysisSustainSeconds.clamp(0.5, 30.0),
      analysisHoldSeconds: config.analysisHoldSeconds.clamp(0.0, 600.0),
      keywords: AppConfig.normalizePhrases(config.keywords),
      safeWords: AppConfig.normalizePhrases(config.safeWords),
      keywordQualityBoostMinutes: config.keywordQualityBoostMinutes.clamp(
        15,
        360,
      ),
      sttEndpoint: config.sttEndpoint.trim(),
      captureSampleRate: config.captureSampleRate.clamp(8000, 48000),
      quietSampleRate: config.quietSampleRate.clamp(8000, 48000),
      adaptiveLoudnessDb: config.adaptiveLoudnessDb.clamp(-90.0, 0.0),
      sleepCycleMinutesByIndex: _normalizedSleepCycleMinutes(
        config.sleepCycleMinutesByIndex,
      ),
      recordingSchedule: config.recordingSchedule.normalize(),
    );
    final scheduleChanged =
        _config.valueOrNull?.recordingSchedule != normalized.recordingSchedule;
    if (_backendSessionKey != _sessionKey(normalized, _secrets.valueOrNull)) {
      _backendSession = null;
      _backendSessionKey = null;
    }
    _feedback.enabled = normalized.verbalCuesEnabled;
    if (normalized.sleepCycleAlarmsEnabled) {
      await _localNotifications.requestPermission();
    }
    await _settingsStore.saveConfig(normalized);
    _config.add(normalized);
    _captureAuthPolicy.updateAccountState(
      accountRequired: normalized.hasSupabaseAuthConfig,
      signedIn: _hasAuthenticatedCaptureSession(_secrets.valueOrNull),
    );
    String? liveHandoffFailure;
    if (previousConfig != null &&
        _recorder.isRecording &&
        _captureConfigSignature(previousConfig) !=
            _captureConfigSignature(normalized)) {
      try {
        final handoff = await _recorder.reconfigure(normalized);
        _backendSession = null;
        _backendSessionKey = null;
        _diagnostics.add(
          'Recording configuration handoff ${handoff.handoffId}: '
          '${handoff.fromCaptureSessionId} -> ${handoff.toCaptureSessionId}; '
          'overlap ${handoff.overlap.inMilliseconds}ms.',
        );
        _message.add(
          'Recording settings applied with ${handoff.overlap.inMilliseconds} ms of overlap and no intentional gap.',
        );
      } catch (error) {
        _diagnostics.add('Live recording configuration handoff failed: $error');
        liveHandoffFailure =
            'Settings were saved, but the live recorder kept the previous capture settings because the parallel handoff failed: $error';
        _message.add(liveHandoffFailure);
      }
    }
    final settingsSyncError = await _syncPortableSettingsToSupabase(normalized);
    if (liveHandoffFailure == null) {
      _message.add(
        settingsSyncError == null
            ? 'Settings saved.'
            : 'Settings saved on this device. Account sync failed: $settingsSyncError',
      );
    } else if (settingsSyncError != null) {
      _message.add(
        '$liveHandoffFailure Account sync also failed: $settingsSyncError',
      );
    }
    if (settingsSyncError != null) {
      _diagnostics.add(settingsSyncError);
    }
    if (RuntimePlatform.isWeb) {
      // Account/settings mode on the web has no dart:io recording index or
      // native scheduler to reconcile after a configuration save.
      return;
    }
    // Battery-saver / network-policy may have changed; re-evaluate the gate (and
    // report the new policy to the backend) before draining.
    await _refreshTransferStatus();
    requestUploadDrain();
    await _enforceRetention();
    // Re-register OS events and reconcile capture when the schedule was edited.
    if (scheduleChanged) {
      await _scheduler.sync(normalized.recordingSchedule);
      await _syncScheduleForegroundService(normalized.recordingSchedule);
      await _reconcileWithSchedule(normalized.recordingSchedule);
    }
    // Re-arm context sources for any change to trigger or schedule config.
    await _updateContextTriggers();
  }

  List<double> _normalizedSleepCycleMinutes(List<double> minutes) {
    return minutes
        .map((entry) => entry.clamp(75.0, 120.0).toDouble())
        .where((entry) => entry.isFinite)
        .take(12)
        .toList(growable: false);
  }

  /// Request the permissions the armed context-trigger [kinds] depend on:
  /// notifications (background consent prompt), Bluetooth (connect/nearby), and
  /// location (Wi-Fi SSID, and BLE scanning on older Android). Without these the
  /// affected triggers silently never fire. Best-effort; failures are logged.
  Future<void> requestContextTriggerPermissions(
    Set<ContextTriggerKind> kinds,
  ) async {
    await _localNotifications.requestPermission();
    final needsBluetooth =
        kinds.contains(ContextTriggerKind.bluetoothConnect) ||
        kinds.contains(ContextTriggerKind.nearbyDevice);
    final needsLocation =
        needsBluetooth || kinds.contains(ContextTriggerKind.wifiChange);
    try {
      if (needsBluetooth) {
        if (RuntimePlatform.isAndroid) {
          await [
            Permission.bluetoothScan,
            Permission.bluetoothConnect,
          ].request();
        } else if (RuntimePlatform.isIOS) {
          await Permission.bluetooth.request();
        }
      }
      if (needsLocation &&
          (RuntimePlatform.isAndroid || RuntimePlatform.isIOS)) {
        await Permission.locationWhenInUse.request();
      }
    } catch (error) {
      _diagnostics.add('Context permission request failed: $error');
    }
  }

  // --- Onboarding & consent --------------------------------------------------

  bool _hasValidConsent(ConsentRecord? record) {
    return record != null &&
        record.consentVersion == kConsentVersion &&
        record.hasRequiredConsents;
  }

  AppConfig _seedSupabaseDefaults(AppConfig config) {
    final url = config.supabaseUrl.trim().isEmpty
        ? kDefaultSupabaseUrl.trim()
        : config.supabaseUrl;
    final key = config.supabaseAnonKey.trim().isEmpty
        ? kDefaultSupabaseAnonKey.trim()
        : config.supabaseAnonKey;
    if (url == config.supabaseUrl && key == config.supabaseAnonKey) {
      return config;
    }
    return config.copyWith(supabaseUrl: url, supabaseAnonKey: key);
  }

  /// Finalize onboarding: persist the consent [record] locally, apply the
  /// granted optional consents to feature flags, request the matching OS
  /// permissions, sync the record to Supabase when signed in, and unlock the
  /// main UI.
  Future<void> completeOnboarding(ConsentRecord record) async {
    if (!_hasValidConsent(record)) {
      throw StateError(
        'Microphone recording consent is required before Sonus Auris can start.',
      );
    }
    _consentRecord = record;
    await _settingsStore.saveConsentRecord(record);
    await _applyConsentToConfig(record);
    await requestOnboardingPermissions(record);
    await _maybeSyncConsent();
    _onboardingComplete.value = true;
    _diagnostics.add('Onboarding completed (consent $kConsentVersion).');
  }

  Future<void> _applyConsentToConfig(ConsentRecord record) async {
    if (!_config.hasValue) {
      return;
    }
    final updated = _config.value.copyWith(
      sleepMotionSensorConsent: record.granted(ConsentItem.motion),
      locationTaggingEnabled: record.granted(ConsentItem.location),
    );
    _config.add(updated);
    await _settingsStore.saveConfig(updated);
  }

  /// Requests the OS permissions for the consents the user granted. Motion
  /// (accelerometer) needs no Android runtime permission and prompts on first use
  /// on iOS, so it is not requested here. Best-effort; failures are logged.
  Future<void> requestOnboardingPermissions(ConsentRecord record) async {
    try {
      if (record.granted(ConsentItem.microphone)) {
        await Permission.microphone.request();
      }
      if (record.granted(ConsentItem.notifications)) {
        await _localNotifications.requestPermission();
      }
      if (record.granted(ConsentItem.location) &&
          (RuntimePlatform.isAndroid || RuntimePlatform.isIOS)) {
        await Permission.locationWhenInUse.request();
      }
      if (record.granted(ConsentItem.bluetooth)) {
        if (RuntimePlatform.isAndroid) {
          await [
            Permission.bluetoothScan,
            Permission.bluetoothConnect,
          ].request();
        } else if (RuntimePlatform.isIOS) {
          await Permission.bluetooth.request();
        }
      }
    } catch (error) {
      _diagnostics.add('Onboarding permission request failed: $error');
    }
  }

  /// Writes the local consent record to Supabase once a session exists. No-op
  /// when there is nothing to sync or no signed-in session yet (it is retried on
  /// the next sign-in / launch).
  Future<void> _maybeSyncConsent() async {
    final record = _consentRecord;
    final config = _config.valueOrNull;
    final secrets = _secrets.valueOrNull;
    if (record == null || record.synced || config == null || secrets == null) {
      return;
    }
    if (!_supabaseRestClient.canInsert(config, secrets)) {
      return; // not signed in yet — sync deferred
    }
    final error = await _supabaseRestClient.insertConsent(
      config: config,
      secrets: secrets,
      record: record,
    );
    if (error == null) {
      final synced = record.copyWith(synced: true);
      _consentRecord = synced;
      await _settingsStore.saveConsentRecord(synced);
      _diagnostics.add('Consent synced to Supabase.');
    } else {
      _diagnostics.add('Consent sync deferred: $error');
    }
  }

  Future<void> saveSecrets(CloudSecrets secrets) async {
    // copyWith (not a fresh constructor) so Supabase session fields — which have
    // no settings form — are always carried through; reconstructing the object
    // by hand previously dropped them and erased the stored identity token.
    final normalized = secrets.copyWith(
      s3AccessKeyId: secrets.s3AccessKeyId.trim(),
      s3SecretAccessKey: secrets.s3SecretAccessKey.trim(),
      s3SessionToken: secrets.s3SessionToken.trim(),
      backendDeviceToken: secrets.backendDeviceToken.trim(),
    );
    if (_backendSessionKey != _sessionKey(_config.valueOrNull, normalized)) {
      _backendSession = null;
      _backendSessionKey = null;
    }
    await _settingsStore.saveSecrets(normalized);
    _secrets.add(normalized);
    _message.add('Cloud credentials saved.');
    await _ensureSupabaseReady();
    requestUploadDrain();
  }

  String _captureConfigSignature(AppConfig config) {
    return jsonEncode({
      'segmentMinutes': config.segmentMinutes,
      'overlapSeconds': config.overlapSeconds,
      'bitRate': config.bitRate,
      'sampleRate': config.sampleRate,
      'channels': config.channels,
      'useCase': config.useCase,
      'micSensitivity': config.micSensitivity,
      'noiseTriggerSensitivity': config.noiseTriggerSensitivity,
      'bassGainDb': config.bassGainDb,
      'midGainDb': config.midGainDb,
      'trebleGainDb': config.trebleGainDb,
      'autoGain': config.autoGain,
      'noiseSuppress': config.noiseSuppress,
      'acousticAnalysisEnabled': config.acousticAnalysisEnabled,
      'analysisActivationDb': config.analysisActivationDb,
      'analysisSustainSeconds': config.analysisSustainSeconds,
      'analysisHoldSeconds': config.analysisHoldSeconds,
      'snoreDetectionEnabled': config.snoreDetectionEnabled,
      'sleepAnalysisEnabled': config.sleepAnalysisEnabled,
      'sleepCycleAlarmsEnabled': config.sleepCycleAlarmsEnabled,
      'sleepCycleMinutesByIndex': config.sleepCycleMinutesByIndex,
      'musicDetectionEnabled': config.musicDetectionEnabled,
      'speechDetectionEnabled': config.speechDetectionEnabled,
      'adaptiveQualityEnabled': config.adaptiveQualityEnabled,
      'captureSampleRate': config.captureSampleRate,
      'quietSampleRate': config.quietSampleRate,
      'adaptiveLoudnessDb': config.adaptiveLoudnessDb,
    });
  }

  Future<void> deleteAccount({required String confirmedEmail}) async {
    if (!_config.hasValue || !_secrets.hasValue) {
      const message = 'Account data is still loading. Try deletion again.';
      _message.add(message);
      throw StateError(message);
    }
    await _ensureFreshSupabaseToken();
    final config = _config.value;
    final secrets = _secrets.value;
    if (config.backendBaseUrl.trim().isEmpty) {
      const message = 'Backend URL is required before deleting your account.';
      _message.add(message);
      throw StateError(message);
    }
    if (!secrets.hasSupabaseToken) {
      const message = 'Sign in before deleting your account.';
      _message.add(message);
      throw StateError(message);
    }
    try {
      if (_captureLifecycle.value.capabilities.canStop) {
        await stopRecording();
      }
      await _playback.stop();
      await _backendClient.deleteAccount(
        config: config,
        secrets: secrets,
        confirmedEmail: confirmedEmail,
      );
      await _segmentIndex.clearAll();
      _segments.add(const []);
      _pendingAlertEvents.clear();
      await _persistPendingAlerts();
      _sleepCycleProfile = const SleepCycleProfile();
      await _settingsStore.saveSleepCycleProfile(_sleepCycleProfile);
      _detectionsList.add(const []);
      _consentRequest.add(null);
      _backendSession = null;
      _backendSessionKey = null;
      await _persistSecrets(const CloudSecrets());
      await _settingsStore.clearPendingSupabaseAuth();
      _deviceHeartbeatTimer?.cancel();
      _deviceHeartbeatTimer = null;
      _devicePresenceClient.close();
      _rustDevicePresenceClient.close();
      _accountDevices.add(const <interfaces.DeviceRecord>[]);
      _devicePresence.add(const DevicePresenceSnapshot());
      _accountGroupId = '';
      _accountGroup.add(null);
      _message.add('Account deleted and local data cleared.');
    } catch (error) {
      final message = _describeError(error);
      _message.add(message);
      throw StateError(message);
    }
  }

  /// Revokes the Supabase session (best-effort server-side) and clears the
  /// stored identity and device token so the next sign-in re-registers cleanly.
  Future<void> signOutSupabase({bool keepRecording = false}) async {
    final secrets = _secrets.valueOrNull;
    if (secrets != null && secrets.hasSupabaseToken && _config.hasValue) {
      await _authClient.signOut(
        config: _config.value,
        accessToken: secrets.supabaseAccessToken,
      );
    }
    await _applySignedOutCaptureChoice(keepRecording: keepRecording);
    // Drop the device token too: it is bound to the signed-out account, so a
    // different user signing in on this device must get a fresh registration.
    final cleared = (secrets ?? const CloudSecrets())
        .withoutSupabaseSession()
        .copyWith(backendDeviceToken: '');
    _backendSession = null;
    _backendSessionKey = null;
    _supabaseRefreshTimer?.cancel();
    _supabaseRefreshTimer = null;
    _deviceHeartbeatTimer?.cancel();
    _deviceHeartbeatTimer = null;
    _telemetryRealtimeClient.close();
    _devicePresenceClient.close();
    _rustDevicePresenceClient.close();
    _accountDevices.add(const <interfaces.DeviceRecord>[]);
    _devicePresence.add(const DevicePresenceSnapshot());
    _accountGroupId = '';
    _accountGroup.add(null);
    _pendingTelemetry.clear();
    await _persistPendingTelemetry();
    await _persistSecrets(cleared);
    await _settingsStore.clearPendingSupabaseAuth();
    _accountStatus.add(const AccountStatus());
    _message.add('Signed out.');
  }

  Future<void> _invalidateSupabaseSession({required String message}) async {
    await _applySignedOutCaptureChoice(keepRecording: false);
    final secrets = _secrets.valueOrNull ?? const CloudSecrets();
    final cleared = secrets.withoutSupabaseSession().copyWith(
      backendDeviceToken: '',
    );
    _backendSession = null;
    _backendSessionKey = null;
    _supabaseRefreshTimer?.cancel();
    _supabaseRefreshTimer = null;
    _telemetryRealtimeClient.close();
    _pendingTelemetry.clear();
    await _persistPendingTelemetry();
    await _persistSecrets(cleared);
    _accountStatus.add(const AccountStatus());
    _message.add(message);
  }

  bool _hasAuthenticatedCaptureSession(CloudSecrets? secrets) =>
      secrets != null &&
      secrets.hasFreshSupabaseToken() &&
      supabaseJwtIsPasswordlessAal2(secrets.supabaseAccessToken);

  Future<void> _persistCaptureAuthenticationPolicy() async {
    await Future.wait([
      _settingsStore.saveResumeCaptureAfterSignIn(
        _captureAuthPolicy.resumePending,
      ),
      _settingsStore.saveAllowSignedOutRecording(
        _captureAuthPolicy.allowsSignedOutRecording,
      ),
    ]);
  }

  Future<void> _applySignedOutCaptureChoice({
    required bool keepRecording,
  }) async {
    final lifecycle = _captureLifecycle.value;
    final shouldStop = _captureAuthPolicy.signedOut(
      isRecording: lifecycle.intendsCapture,
      isStarting: lifecycle.isBusy,
      keepRecording: keepRecording,
    );
    if (shouldStop) {
      _diagnostics.add(
        'Authentication ended; pausing capture until the next AAL2 sign-in.',
      );
      await _stopRecording(preserveAuthenticationResume: true);
    } else if (_captureAuthPolicy.allowsSignedOutRecording) {
      _diagnostics.add(
        'Authentication ended; continuing local capture by explicit choice.',
      );
    }
    await _persistCaptureAuthenticationPolicy();
  }

  Future<void> _resumeCaptureAfterAuthentication() async {
    final shouldResume = _captureAuthPolicy.signedIn();
    await _persistCaptureAuthenticationPolicy();
    if (!shouldResume || RuntimePlatform.isWeb) {
      return;
    }
    if (_recorder.isRecording) {
      _captureAuthPolicy.resumedSuccessfully();
      await _persistCaptureAuthenticationPolicy();
      return;
    }
    _diagnostics.add(
      'AAL2 sign-in completed; immediately resuming pre-sign-out capture.',
    );
    await startRecording();
    if (_recorder.isRecording) {
      _captureAuthPolicy.resumedSuccessfully();
      await _persistCaptureAuthenticationPolicy();
      _message.add('Signed in and recording resumed.');
    } else {
      _message.add(
        'Signed in, but recording could not resume. Tap Start to retry.',
      );
    }
  }

  // --- Passwordless sign-in (OTP-only email delivery) -----------------------

  /// Emails a six-digit sign-in code. Same call for sign-in and sign-up — an
  /// unknown address is created when its first code is verified, so there is no
  /// separate sign-up path, password, or delivered authentication link.
  Future<bool> requestSupabaseEmailOtp({required String email}) async {
    if (!_config.hasValue) {
      return false;
    }
    if (!_config.value.hasSupabaseAuthConfig) {
      _message.add('Set the Supabase URL and anon key before signing in.');
      return false;
    }
    try {
      final codeVerifier = SupabaseAuthClient.createPkceVerifier();
      // Current hosted templates render only the numeric token. Retain this
      // short-lived verifier so an already-issued legacy PKCE callback can be
      // handled safely while old emails drain.
      await _settingsStore.savePendingSupabaseAuth(
        PendingSupabaseAuth(
          codeVerifier: codeVerifier,
          email: email.trim(),
          supabaseUrl: _config.value.supabaseUrl.trim(),
          redirectUrl: kSupabaseAuthRedirectUrl.trim(),
          requestedAtUtc: DateTime.now().toUtc(),
        ),
      );
      await _authClient.sendEmailOtp(
        config: _config.value,
        email: email,
        codeVerifier: codeVerifier,
        redirectTo: kSupabaseAuthRedirectUrl,
      );
      _message.add('Six-digit sign-in code sent. Check your email.');
      return true;
    } catch (error) {
      _message.add(_describeError(error));
      return false;
    }
  }

  /// Redeems the emailed code for a session. On success this signs the user in
  /// (creating the account on first use) and runs the post-sign-in sync. If the
  /// account has verified MFA factors, [AccountStatus.mfaRequired] is set and
  /// the caller must complete a factor challenge before treating them as in.
  Future<bool> confirmSupabaseEmailOtp({
    required String email,
    required String code,
  }) async {
    if (!_config.hasValue) {
      return false;
    }
    if (!_config.value.hasSupabaseAuthConfig) {
      _message.add('Set the Supabase URL and anon key before signing in.');
      return false;
    }
    try {
      final session = await _authClient.verifyEmailOtp(
        config: _config.value,
        email: email,
        code: code,
      );
      await _settingsStore.clearPendingSupabaseAuth();
      await _requireExpectedSupabaseIdentity(session, email);
      await _applySupabaseSession(session);
      await _routeFirstFactorSession();
      return true;
    } catch (error) {
      _message.add(_describeError(error));
      return false;
    }
  }

  /// Completes legacy passwordless sign-in from a verified operating-system
  /// deep link. The callback is never logged or persisted; only the resulting
  /// session is.
  Future<bool> consumeSupabaseMagicLink(Uri callback) async {
    if (!_config.hasValue || !_config.value.hasSupabaseAuthConfig) {
      _message.add('Set the Supabase URL and anon key before signing in.');
      return false;
    }
    try {
      final session = await _authClient.consumeMagicLink(
        config: _config.value,
        callback: callback,
      );
      await _applySupabaseSession(session);
      await _routeFirstFactorSession();
      return true;
    } catch (error) {
      _message.add(_describeError(error));
      return false;
    }
  }

  /// Routes only recognized Sonus invitation and Supabase callback URLs.
  /// Ordinary Flutter web launch URLs are deliberately ignored.
  Future<bool> handleIncomingAppLink(Uri uri) async {
    if (uri.scheme == 'sonusauris' &&
        uri.host == 'invite' &&
        uri.path == '/join') {
      final token = (uri.queryParameters['token'] ?? '').trim();
      if (token.length < 32 || token.length > 512) {
        _message.add('That account invitation is invalid.');
        return false;
      }
      _pendingAccountInviteToken = token;
      final secrets = _secrets.valueOrNull;
      if (secrets == null || !secrets.hasSupabaseToken) {
        _message.add(
          'Sign in with your 6-digit email code to accept the account '
          'invitation.',
        );
        return true;
      }
      return acceptAccountInvite(token);
    }
    // On Flutter web app_links reports the page's ordinary launch URL as the
    // initial link. A plain `/` navigation is not an authentication callback
    // and must not become a user-visible "targets another app" error.
    final callbackParameters = <String, String>{...uri.queryParameters};
    if (uri.fragment.isNotEmpty) {
      try {
        callbackParameters.addAll(
          Uri.splitQueryString(uri.fragment, encoding: utf8),
        );
      } on FormatException {
        return false;
      }
    }
    const callbackKeys = <String>{
      'code',
      'access_token',
      'token_hash',
      'error',
      'error_description',
    };
    if (!callbackParameters.keys.any(callbackKeys.contains)) {
      return false;
    }
    return handleSupabaseAuthCallback(uri);
  }

  Future<AccountGroupSnapshot?> refreshAccountGroup() async {
    if (!_config.hasValue) return _accountGroup.valueOrNull;
    await _ensureFreshSupabaseToken();
    final secrets = _secrets.valueOrNull ?? const CloudSecrets();
    if (!_accountGroupService.canUse(_config.value, secrets)) {
      return _accountGroup.valueOrNull;
    }
    try {
      final snapshot = await _accountGroupService.load(
        config: _config.value,
        secrets: secrets,
      );
      _accountGroupId = snapshot.groupId;
      _accountGroup.add(snapshot);
      _connectDevicePresence();
      return snapshot;
    } catch (error) {
      // Older deployments may not have the account-group migration yet. Keep
      // same-user presence operational until the migration is deployed.
      _accountGroupId = secrets.supabaseUserId.trim();
      _diagnostics.add('Account group sync: ${_describeError(error)}');
      return _accountGroup.valueOrNull;
    }
  }

  Future<AccountInviteShare?> createAccountInvite({
    required AccountInviteDelivery delivery,
    required String destination,
  }) async {
    if (!_config.hasValue) return null;
    await _ensureFreshSupabaseToken();
    try {
      final invitation = await _accountGroupService.createInvite(
        config: _config.value,
        secrets: _secrets.valueOrNull ?? const CloudSecrets(),
        delivery: delivery,
        destination: destination,
      );
      await refreshAccountGroup();
      return invitation;
    } catch (error) {
      _message.add(_describeError(error));
      return null;
    }
  }

  Future<bool> acceptAccountInvite([String? token]) async {
    final normalized = (token ?? _pendingAccountInviteToken ?? '').trim();
    if (!_config.hasValue || normalized.isEmpty) return false;
    await _ensureFreshSupabaseToken();
    final secrets = _secrets.valueOrNull ?? const CloudSecrets();
    if (!secrets.hasSupabaseToken) {
      _pendingAccountInviteToken = normalized;
      _message.add('Sign in first to accept this invitation.');
      return false;
    }
    try {
      await _accountGroupService.acceptInvite(
        config: _config.value,
        secrets: secrets,
        token: normalized,
      );
      _pendingAccountInviteToken = null;
      await refreshAccountGroup();
      await _syncSupabaseDeviceAndEntitlements();
      _message.add('This device joined the account group.');
      return true;
    } catch (error) {
      _message.add(_describeError(error));
      return false;
    }
  }

  Future<bool> revokeAccountMember(String userId) async {
    if (!_config.hasValue) return false;
    await _ensureFreshSupabaseToken();
    try {
      // Revoke the member's Rust device tokens while Supabase RLS still grants
      // the owner visibility. Once group membership is removed, that binding
      // intentionally disappears and must not be bypassed server-side.
      final devices = await refreshAccountDevices();
      final secrets = _secrets.valueOrNull ?? const CloudSecrets();
      for (final device in devices.where(
        (device) =>
            device.userId == userId && (device.revokedAt ?? '').trim().isEmpty,
      )) {
        final backendError = await _backendClient.revokeDevice(
          config: _config.value,
          secrets: secrets,
          installId: device.deviceId,
        );
        if (backendError != null) {
          _diagnostics.add(backendError);
          _message.add(
            'Could not revoke every server token. No account access was changed; try again.',
          );
          return false;
        }
      }
      await _accountGroupService.revokeMember(
        config: _config.value,
        secrets: secrets,
        userId: userId,
      );
      await refreshAccountGroup();
      await refreshAccountDevices();
      _message.add('Trusted identity and its device access were revoked.');
      return true;
    } catch (error) {
      _message.add(_describeError(error));
      return false;
    }
  }

  Future<bool> revokeAccountInvitation(String invitationId) async {
    if (!_config.hasValue) return false;
    await _ensureFreshSupabaseToken();
    try {
      await _accountGroupService.revokeInvitation(
        config: _config.value,
        secrets: _secrets.valueOrNull ?? const CloudSecrets(),
        invitationId: invitationId,
      );
      await refreshAccountGroup();
      _message.add('Invitation revoked.');
      return true;
    } catch (error) {
      _message.add(_describeError(error));
      return false;
    }
  }

  /// Completes a legacy PKCE sign-in delivered through the registered app link.
  /// Current hosted templates are token-only; this compatibility path remains
  /// for already-issued callbacks and keeps their verifier bound to the device.
  Future<bool> handleSupabaseAuthCallback(Uri uri) async {
    if (!_config.hasValue || !_config.value.hasSupabaseAuthConfig) {
      return false;
    }
    final expected = Uri.tryParse(kSupabaseAuthRedirectUrl);
    if (expected == null ||
        !SupabaseAuthClient.isExpectedMagicLinkCallback(
          callbackUri: uri,
          expectedRedirectUri: expected,
        )) {
      return false;
    }
    if (_authCallbackInProgress) {
      return true;
    }
    _authCallbackInProgress = true;
    try {
      final authorizationCode =
          SupabaseAuthClient.authorizationCodeFromCallback(
            callbackUri: uri,
            expectedRedirectUri: expected,
          );
      final pending = await _settingsStore.loadPendingSupabaseAuth();
      if (pending == null) {
        _message.add(
          'This legacy sign-in link was not requested on this device. '
          'Request a fresh email code.',
        );
        return true;
      }
      if (pending.isExpired() ||
          pending.supabaseUrl != _config.value.supabaseUrl.trim() ||
          pending.redirectUrl != kSupabaseAuthRedirectUrl.trim()) {
        await _settingsStore.clearPendingSupabaseAuth();
        _message.add(
          'This sign-in request expired. Request a fresh email code.',
        );
        return true;
      }
      final session = await _authClient.exchangePkceCode(
        config: _config.value,
        authorizationCode: authorizationCode,
        codeVerifier: pending.codeVerifier,
      );
      await _settingsStore.clearPendingSupabaseAuth();
      await _requireExpectedSupabaseIdentity(session, pending.email);
      await _applySupabaseSession(session);
      await _routeFirstFactorSession();
      return true;
    } catch (error) {
      _message.add(_describeError(error));
      return true;
    } finally {
      _authCallbackInProgress = false;
    }
  }

  Future<void> _requireExpectedSupabaseIdentity(
    SupabaseSession session,
    String expectedEmail,
  ) async {
    if (SupabaseAuthClient.sessionMatchesRequestedEmail(
      session: session,
      requestedEmail: expectedEmail,
    )) {
      return;
    }
    await _authClient.signOut(
      config: _config.value,
      accessToken: session.accessToken,
    );
    throw StateError(
      'The verified account did not match this sign-in request. '
      'Request a fresh link or code.',
    );
  }

  // --- Multi-factor auth ----------------------------------------------------

  /// Lists the signed-in user's MFA factors (for the challenge step and the
  /// Account management screen), refreshing [accountStatus].
  @override
  Future<List<MfaFactor>> refreshMfaFactors() async {
    try {
      await _refreshMfaChallengeState();
      return _accountStatus.value.mfaFactors;
    } catch (error) {
      _markMfaCheckFailed(error);
      return const [];
    }
  }

  /// Begins enrolling an authenticator app; the returned secret/URI must be
  /// confirmed with [verifyMfaEnrollment].
  @override
  Future<TotpEnrollment?> enrollTotpFactor({String? friendlyName}) async {
    final token = await _freshAccessToken();
    if (token == null) {
      return null;
    }
    try {
      return await _authClient.enrollTotp(
        config: _config.value,
        accessToken: token,
        friendlyName: friendlyName,
        issuer: supabaseTotpIssuerForUrl(_config.value.supabaseUrl),
      );
    } catch (error) {
      _message.add(_describeError(error));
      return null;
    }
  }

  /// Begins enrolling an SMS factor; a texted code is sent by [challengeMfaFactor].
  @override
  Future<PhoneEnrollment?> enrollPhoneFactor({
    required String phone,
    String? friendlyName,
  }) async {
    final token = await _freshAccessToken();
    if (token == null) {
      return null;
    }
    try {
      return await _authClient.enrollPhone(
        config: _config.value,
        accessToken: token,
        phone: phone,
        friendlyName: friendlyName,
      );
    } catch (error) {
      _message.add(_describeError(error));
      return null;
    }
  }

  /// Starts a challenge for a factor (sends the SMS for phone factors). Returns
  /// the challenge id to pass to [verifyMfaFactor].
  @override
  Future<String?> challengeMfaFactor(String factorId) async {
    final token = await _freshAccessToken();
    if (token == null) {
      return null;
    }
    try {
      return await _authClient.challengeFactor(
        config: _config.value,
        accessToken: token,
        factorId: factorId,
      );
    } catch (error) {
      _message.add(_describeError(error));
      return null;
    }
  }

  /// Verifies a factor code, upgrading the session to aal2. Used both to finish
  /// enrollment and to satisfy the sign-in MFA challenge; on success the
  /// post-sign-in sync runs and the MFA gate clears.
  @override
  Future<bool> verifyMfaFactor({
    required String factorId,
    required String challengeId,
    required String code,
    bool completesSignIn = false,
  }) async {
    final token = await _freshAccessToken();
    if (token == null) {
      return false;
    }
    try {
      final session = await _authClient.verifyFactor(
        config: _config.value,
        accessToken: token,
        factorId: factorId,
        challengeId: challengeId,
        code: code,
      );
      await _applySupabaseSession(session);
      final decision = await _refreshMfaChallengeState();
      if (decision != _MfaGateDecision.authorized) {
        throw StateError(
          'Supabase did not issue an AAL2 session after verification.',
        );
      }
      final recoveredVoiceUnlock = await voiceUnlock
          .completeAccountRecoveryAfterFreshAal2();
      if (recoveredVoiceUnlock) {
        _message.add(
          'Fresh email and two-factor verification completed. Voice unlock was reset.',
        );
      }
      if (completesSignIn) {
        // Authentication is complete as soon as the AAL2 session and verified
        // factor are persisted. Account/device sync is best-effort background
        // work and must not leave the MFA screen spinning when a cloud
        // connection is slow or unavailable.
        unawaited(
          _onSignedIn(successMessage: 'Signed in.').catchError((
            Object error,
            StackTrace stack,
          ) {
            _diagnostics.add(
              'Post-sign-in account sync will retry: ${_describeError(error)}',
              event: 'post_sign_in_sync_error',
              stack: stack,
            );
          }),
        );
      } else {
        _message.add('Two-factor authentication updated.');
      }
      return true;
    } catch (error) {
      _message.add(_describeError(error));
      return false;
    }
  }

  /// Removes an enrolled factor after user confirmation.
  Future<bool> unenrollMfaFactor(String factorId) async {
    final token = await _freshAccessToken();
    if (token == null) {
      return false;
    }
    try {
      final factors = await _listMfaFactors();
      final target = factors
          .where((factor) => factor.id == factorId)
          .firstOrNull;
      final verifiedCount = factors.where((factor) => factor.isVerified).length;
      if (target?.isVerified == true && verifiedCount <= 1) {
        throw StateError(
          'Two-factor authentication is mandatory. Add and verify another '
          'method before removing this one.',
        );
      }
      await _authClient.unenrollFactor(
        config: _config.value,
        accessToken: token,
        factorId: factorId,
      );
      await refreshMfaFactors();
      _message.add('Removed a two-factor method.');
      return true;
    } catch (error) {
      _message.add(_describeError(error));
      return false;
    }
  }

  // --- Store billing (Sonus Auris Plus) -------------------------------------

  /// Store metadata (localized price) for the Plus subscription, or empty off
  /// Android/iOS.
  Future<List<ProductDetails>> plusProducts() => _billing.products();

  /// Launches the store purchase sheet for Plus. The outcome arrives async on
  /// the purchase stream, which verifies server-side then refreshes entitlements.
  Future<bool> purchasePlus() => _billing.buyPlus();

  /// Replays completed purchases ("Restore purchases").
  Future<void> restorePlusPurchases() => _billing.restorePurchases();

  // --- Shared post-sign-in + MFA/entitlements helpers -----------------------

  Future<void> _routeFirstFactorSession() async {
    final decision = await _refreshMfaChallengeState();
    switch (decision) {
      case _MfaGateDecision.enroll:
        _message.add(
          'Set up an authenticator app or verified phone to finish signing in.',
        );
        return;
      case _MfaGateDecision.challenge:
        _message.add('Enter your two-factor code to finish signing in.');
        return;
      case _MfaGateDecision.authorized:
        await _onSignedIn(successMessage: 'Signed in.');
        return;
    }
  }

  Future<void> _onSignedIn({required String successMessage}) async {
    final secrets = _secrets.valueOrNull;
    if (secrets == null ||
        !supabaseJwtIsPasswordlessAal2(secrets.supabaseAccessToken) ||
        _accountStatus.value.mfaEnrollmentRequired ||
        _accountStatus.value.mfaRequired ||
        _accountStatus.value.mfaCheckFailed) {
      throw StateError(
        'A verified second factor and an AAL2 session are required.',
      );
    }
    await _syncPortableSettingsFromSupabase();
    if (_pendingAccountInviteToken != null) {
      await acceptAccountInvite(_pendingAccountInviteToken);
    } else {
      await refreshAccountGroup();
    }
    await _ensureDeviceRegistered();
    await _syncSupabaseDeviceAndEntitlements();
    _connectDevicePresence();
    _scheduleDeviceHeartbeat();
    await _maybeSyncConsent();
    _message.add(successMessage);
    requestUploadDrain();
  }

  Future<List<MfaFactor>> _listMfaFactors() async {
    final token = await _freshAccessToken();
    if (token == null) {
      throw StateError('The Supabase access token is missing.');
    }
    return _authClient.listFactors(config: _config.value, accessToken: token);
  }

  /// Resolves the only safe state after the passwordless first factor.
  /// Enforces mandatory MFA after every first-factor sign-in: enrollment or a
  /// verification challenge blocks account access until an AAL2 session exists.
  Future<_MfaGateDecision> _refreshMfaChallengeState() async {
    final factors = await _listMfaFactors();
    final hasVerified = factors.any((factor) => factor.isVerified);
    final secrets = _secrets.valueOrNull;
    final passwordlessAal2 =
        secrets != null &&
        supabaseJwtIsPasswordlessAal2(secrets.supabaseAccessToken);
    final enrollmentRequired = !hasVerified;
    final pending = hasVerified && !passwordlessAal2;
    _accountStatus.add(
      _accountStatus.value.copyWith(
        mfaEnrollmentRequired: enrollmentRequired,
        mfaRequired: pending,
        mfaCheckFailed: false,
        mfaFactors: factors,
      ),
    );
    if (enrollmentRequired) {
      return _MfaGateDecision.enroll;
    }
    if (pending) {
      return _MfaGateDecision.challenge;
    }
    return _MfaGateDecision.authorized;
  }

  void _markMfaCheckFailed(Object error) {
    _diagnostics.add('Reading MFA factors failed: ${_describeError(error)}');
    _accountStatus.add(
      _accountStatus.value.copyWith(
        mfaEnrollmentRequired: false,
        mfaRequired: false,
        mfaCheckFailed: true,
        mfaFactors: const [],
      ),
    );
    _message.add(
      'Could not verify two-factor security. Account access remains locked; '
      'check your connection and retry.',
    );
  }

  Future<String?> _freshAccessToken() async {
    if (!_config.hasValue) {
      return null;
    }
    await _ensureFreshSupabaseToken();
    final secrets = _secrets.valueOrNull;
    if (secrets == null || !secrets.hasSupabaseToken) {
      _message.add('Sign in first.');
      return null;
    }
    final expiry = secrets.supabaseTokenExpiresAtUtc;
    if (expiry == null || !expiry.isAfter(DateTime.now().toUtc())) {
      await _invalidateSupabaseSession(
        message: 'Your secure session expired. Sign in again.',
      );
      return null;
    }
    return secrets.supabaseAccessToken.trim();
  }

  /// Registers this install in the Supabase `devices` table and refreshes the
  /// plan / device-limit gate. De-duplicated; safe to call on every sign-in and
  /// heartbeat. A revoked own-device row halts cloud sync via [AccountStatus].
  Future<void> _syncSupabaseDeviceAndEntitlements() async {
    final inFlight = _supabaseDeviceSyncInFlight;
    if (inFlight != null) {
      return inFlight;
    }
    final future = _runSupabaseDeviceAndEntitlementsSync();
    _supabaseDeviceSyncInFlight = future;
    try {
      await future;
    } finally {
      _supabaseDeviceSyncInFlight = null;
    }
  }

  Future<void> _runSupabaseDeviceAndEntitlementsSync() async {
    if (!_config.hasValue) {
      return;
    }
    await _ensureFreshSupabaseToken();
    final config = _config.value;
    final secrets = _secrets.valueOrNull ?? const CloudSecrets();
    if (!_deviceRegistry.canUse(config, secrets)) {
      return;
    }
    final registration = await _deviceRegistry.registerOrHeartbeat(
      config: config,
      secrets: secrets,
      platform: _platformName(),
    );
    if (registration.error != null) {
      _diagnostics.add('Device registry sync: ${registration.error}');
    }
    final ownRevoked = (registration.device?.revokedAt ?? '').trim().isNotEmpty;
    await _refreshEntitlementsAndDeviceGate(deviceRevoked: ownRevoked);
    if (ownRevoked) {
      // A remote owner revocation is discovered by the ten-minute durable
      // heartbeat even if Realtime was unavailable. Stop advertising presence
      // and stop retrying the revoked Rust token immediately.
      _deviceHeartbeatTimer?.cancel();
      _devicePresenceClient.close();
      _rustDevicePresenceClient.close();
    }
  }

  /// Refreshes the owner-scoped device list shown by mobile, desktop, and web.
  Future<List<interfaces.DeviceRecord>> refreshAccountDevices() async {
    if (!_config.hasValue) return _accountDevices.value;
    await _ensureFreshSupabaseToken();
    final secrets = _secrets.valueOrNull ?? const CloudSecrets();
    final listing = await _deviceRegistry.fetchDevices(
      config: _config.value,
      secrets: secrets,
    );
    if (listing.error != null) {
      _diagnostics.add('Device listing: ${listing.error}');
      _message.add(listing.error);
      return _accountDevices.value;
    }
    final devices = [...listing.devices]
      ..sort((a, b) {
        final aSeen = DateTime.tryParse(a.lastSeenAt);
        final bSeen = DateTime.tryParse(b.lastSeenAt);
        return (bSeen ?? DateTime.fromMillisecondsSinceEpoch(0)).compareTo(
          aSeen ?? DateTime.fromMillisecondsSinceEpoch(0),
        );
      });
    _accountDevices.add(List<interfaces.DeviceRecord>.unmodifiable(devices));
    return devices;
  }

  Future<bool> revokeAccountDevice(String deviceId) async {
    if (!_config.hasValue) return false;
    await _ensureFreshSupabaseToken();
    final secrets = _secrets.valueOrNull ?? const CloudSecrets();
    // Invalidate the opaque Rust token first. Supabase RLS can still authorize
    // this install while its registry row is active; the following durable row
    // revocation then removes it from the primary registry too.
    final backendError = await _backendClient.revokeDevice(
      config: _config.value,
      secrets: secrets,
      installId: deviceId,
    );
    if (backendError != null) {
      _diagnostics.add(backendError);
      _message.add(
        'Could not revoke the server token. No device access was changed; try again.',
      );
      return false;
    }
    final result = await _deviceRegistry.revokeDevice(
      config: _config.value,
      secrets: secrets,
      deviceId: deviceId,
    );
    if (result.error != null) {
      _message.add(result.error);
      return false;
    }
    await refreshAccountDevices();
    if (deviceId.trim() == _config.value.deviceId) {
      _accountStatus.add(_accountStatus.value.copyWith(deviceRevoked: true));
      _deviceHeartbeatTimer?.cancel();
      _devicePresenceClient.close();
      _rustDevicePresenceClient.close();
    }
    _message.add('Device access revoked.');
    return true;
  }

  Future<bool> renameAccountDevice({
    required String deviceId,
    required String displayName,
  }) async {
    if (!_config.hasValue) return false;
    await _ensureFreshSupabaseToken();
    final result = await _deviceRegistry.renameDevice(
      config: _config.value,
      secrets: _secrets.valueOrNull ?? const CloudSecrets(),
      deviceId: deviceId,
      displayName: displayName,
    );
    if (result.error != null) {
      _message.add(result.error);
      return false;
    }
    await refreshAccountDevices();
    _message.add('Device renamed.');
    return true;
  }

  void _connectDevicePresence() {
    final config = _config.valueOrNull;
    final secrets = _secrets.valueOrNull;
    if (config == null ||
        secrets == null ||
        !config.hasSupabaseAuthConfig ||
        !secrets.hasSupabaseToken ||
        !supabaseJwtIsPasswordlessAal2(secrets.supabaseAccessToken) ||
        secrets.supabaseUserId.trim().isEmpty) {
      _devicePresenceClient.close();
      _rustDevicePresenceClient.close();
      return;
    }
    _devicePresenceClient.connect(
      config: config,
      accessToken: secrets.supabaseAccessToken,
      userId: _accountGroupId.isNotEmpty
          ? _accountGroupId
          : secrets.supabaseUserId,
      deviceId: config.deviceId,
      platform: _platformName(),
    );
    _rustDevicePresenceClient.connect(config: config, secrets: secrets);
  }

  void _emitCombinedDevicePresence() {
    final combined = <String>{
      ..._latestSupabasePresence.onlineDeviceIds,
      ..._latestRustPresence.onlineDeviceIds,
    };
    _devicePresence.add(
      DevicePresenceSnapshot(
        connected:
            _latestSupabasePresence.connected || _latestRustPresence.connected,
        onlineDeviceIds: Set<String>.unmodifiable(combined),
        syncedAtUtc: DateTime.now().toUtc(),
      ),
    );
  }

  void _scheduleDeviceHeartbeat() {
    _deviceHeartbeatTimer?.cancel();
    final secrets = _secrets.valueOrNull;
    if (secrets == null || !secrets.hasSupabaseToken) return;
    _deviceHeartbeatTimer = Timer.periodic(_deviceHeartbeatInterval, (_) {
      unawaited(_heartbeatDevices());
    });
  }

  Future<void> _heartbeatDevices() async {
    await _syncSupabaseDeviceAndEntitlements();
    final config = _config.valueOrNull;
    final secrets = _secrets.valueOrNull;
    if (config == null || secrets == null) return;
    final error = await _backendClient.heartbeatDevice(
      config: config,
      secrets: secrets,
    );
    if (error != null) {
      _diagnostics.add('Rust device heartbeat: $error');
    }
  }

  /// Fetches entitlements and recomputes the device-limit gate for this install,
  /// updating [accountStatus]. Also called after a verified purchase.
  Future<void> _refreshEntitlementsAndDeviceGate({bool? deviceRevoked}) async {
    if (!_config.hasValue) {
      return;
    }
    final config = _config.value;
    final secrets = _secrets.valueOrNull ?? const CloudSecrets();
    if (!_entitlements.canUse(config, secrets)) {
      return;
    }
    final result = await _entitlements.fetch(
      config: config,
      secrets: secrets,
      force: true,
    );
    if (result.error != null) {
      _diagnostics.add('Entitlements sync: ${result.error}');
    }
    final snapshot = result.entitlements;
    final listing = await _deviceRegistry.fetchDevices(
      config: config,
      secrets: secrets,
    );
    if (listing.error != null) {
      _diagnostics.add('Device listing: ${listing.error}');
    } else {
      _accountDevices.add(
        List<interfaces.DeviceRecord>.unmodifiable(listing.devices),
      );
    }
    final activeRecorders = activeRecorderDevices(listing.devices);
    final overLimit = selectDeviceIdsOverLimit(
      listing.devices,
      snapshot.deviceLimit,
    );
    final current = _accountStatus.value;
    _accountStatus.add(
      current.copyWith(
        deviceRevoked: deviceRevoked ?? current.deviceRevoked,
        activeRecorderDeviceCount: activeRecorders.length,
        exceededDeviceLimit: overLimit.contains(config.deviceId),
        plan: snapshot.plan,
        deviceLimit: snapshot.deviceLimit,
        features: snapshot.features,
      ),
    );
  }

  Future<void> _applySupabaseSession(SupabaseSession session) async {
    if (!session.hasPasswordlessFirstFactor) {
      throw StateError(
        'Supabase did not return a passwordless session. Sign in again.',
      );
    }
    final current = _secrets.valueOrNull ?? const CloudSecrets();
    // A refresh response often omits the user object; keep the known email then.
    final email = session.email.trim().isEmpty
        ? current.supabaseEmail
        : session.email;
    // GoTrue refresh responses may omit `user` too. Preserve the known immutable
    // subject for those responses, but always prefer the value returned by a
    // full sign-in/sign-up response.
    final userId = session.userId.trim().isEmpty
        ? current.supabaseUserId
        : session.userId;
    // Never blank an existing refresh token if the response omitted one — that
    // would strand us with no way to refresh again until the next manual login.
    final refreshToken = session.refreshToken.trim().isEmpty
        ? current.supabaseRefreshToken
        : session.refreshToken;
    final claims = decodeSupabaseJwtPayload(session.accessToken) ?? const {};
    final rawSessionId = claims['session_id'];
    final sessionId = rawSessionId is String ? rawSessionId.trim() : '';
    final sameSession = sessionId.isNotEmpty
        ? sessionId == current.supabaseSessionId.trim()
        : current.supabaseSessionId.trim().isEmpty &&
              current.supabaseSessionStartedAtUtc != null &&
              current.supabaseUserId.trim() == userId.trim();
    final issuedAtSeconds = claims['iat'];
    final issuedAt = issuedAtSeconds is num
        ? DateTime.fromMillisecondsSinceEpoch(
            issuedAtSeconds.toInt() * 1000,
            isUtc: true,
          )
        : DateTime.now().toUtc();
    final sessionStartedAt = sameSession
        ? current.supabaseSessionStartedAtUtc ?? issuedAt
        : issuedAt;
    // If a *different* user signed in, the existing device token belongs to the
    // previous account — drop it so the next backend call re-registers under the
    // new identity instead of writing this user's audio into the old account.
    // Email is intentionally not used as the authority here: it is mutable and
    // can be re-used after account deletion. The immutable Auth subject is the
    // account boundary. A one-time re-registration is also safer when upgrading
    // a legacy installation that has a device token but no persisted subject.
    final identityChanged =
        session.userId.trim().isNotEmpty &&
        current.supabaseUserId.trim() != session.userId.trim();
    var next = current.copyWith(
      supabaseAccessToken: session.accessToken,
      supabaseRefreshToken: refreshToken,
      supabaseAccessTokenExpiresAt: session.expiresAtUtc
          .toUtc()
          .toIso8601String(),
      supabaseSessionId: sessionId,
      supabaseSessionStartedAt: sessionStartedAt.toIso8601String(),
      supabaseReauthReminderCheckpoint: sameSession
          ? current.supabaseReauthReminderCheckpoint
          : '',
      supabaseUserId: userId,
      supabaseEmail: email,
    );
    if (identityChanged) {
      next = next.copyWith(backendDeviceToken: '');
      _backendSession = null;
      _backendSessionKey = null;
      _pendingTelemetry.clear();
      await _persistPendingTelemetry();
    }
    await _persistSecrets(next);
    _captureAuthPolicy.updateAccountState(
      accountRequired: _config.value.hasSupabaseAuthConfig,
      signedIn: session.isPasswordlessAal2,
    );
    if (session.isPasswordlessAal2) {
      _connectTelemetryRealtime();
      _connectDevicePresence();
      _diagnostics.add(
        'Supabase telemetry streaming started.',
        event: 'telemetry.streaming_started',
      );
    } else {
      _telemetryRealtimeClient.close();
      _devicePresenceClient.close();
      _rustDevicePresenceClient.close();
      final hasVerified = _accountStatus.value.verifiedMfaFactors.isNotEmpty;
      _accountStatus.add(
        _accountStatus.value.copyWith(
          mfaEnrollmentRequired: !hasVerified,
          mfaRequired: hasVerified,
          mfaCheckFailed: false,
        ),
      );
    }
    _scheduleSupabaseTokenRefresh();
    _scheduleTelemetryFlush();
    if (session.isPasswordlessAal2) {
      final expired = await _enforceSessionReauthenticationPolicy();
      if (!expired) {
        await _resumeCaptureAfterAuthentication();
      }
    }
  }

  void _queueDiagnosticTelemetry(DiagnosticEntry entry) {
    final config = _config.valueOrNull;
    final secrets = _secrets.valueOrNull;
    if (config == null ||
        secrets == null ||
        !_supabaseRestClient.canInsert(config, secrets)) {
      return;
    }
    unawaited(_oresTelemetryBridge.record(entry).catchError((_) {}));
  }

  Future<void> _enqueueOresTelemetry(List<ClientTelemetryEvent> events) async {
    if (events.isEmpty) {
      return;
    }
    final config = _config.valueOrNull;
    final secrets = _secrets.valueOrNull;
    if (config == null ||
        secrets == null ||
        !_supabaseRestClient.canInsert(config, secrets)) {
      return;
    }
    _pendingTelemetry.addAll(events);
    if (_pendingTelemetry.length > _maxPendingTelemetry) {
      _pendingTelemetry.removeRange(
        0,
        _pendingTelemetry.length - _maxPendingTelemetry,
      );
    }
    await _persistPendingTelemetry();
    _connectTelemetryRealtime();
    for (final telemetry in events) {
      _telemetryRealtimeClient.publish(
        _supabaseRestClient.toOrganizationTelemetryEntry(
          _supabaseRestClient.sanitizeTelemetryRow(
            telemetry.toSupabaseRow(config.deviceId),
          ),
        ),
      );
    }
    _scheduleTelemetryFlush();
  }

  void _connectTelemetryRealtime() {
    final config = _config.valueOrNull;
    final secrets = _secrets.valueOrNull;
    if (config == null ||
        secrets == null ||
        !config.hasSupabaseAuthConfig ||
        !secrets.hasSupabaseToken ||
        !supabaseJwtIsPasswordlessAal2(secrets.supabaseAccessToken) ||
        secrets.supabaseUserId.trim().isEmpty) {
      return;
    }
    _telemetryRealtimeClient.connect(
      config: config,
      accessToken: secrets.supabaseAccessToken,
      userId: secrets.supabaseUserId,
    );
  }

  Future<void> _persistPendingTelemetry() =>
      _settingsStore.savePendingTelemetry(_pendingTelemetry);

  void _scheduleTelemetryFlush({
    Duration delay = const Duration(milliseconds: 250),
  }) {
    if (_pendingTelemetry.isEmpty || _telemetryFlushInFlight) {
      return;
    }
    final config = _config.valueOrNull;
    final secrets = _secrets.valueOrNull;
    if (config == null ||
        secrets == null ||
        !_supabaseRestClient.canInsert(config, secrets)) {
      return;
    }
    if (_telemetryFlushTimer?.isActive ?? false) {
      return;
    }
    _telemetryFlushTimer = Timer(delay, () {
      unawaited(_flushTelemetry());
    });
  }

  Future<void> _flushTelemetry() async {
    if (_telemetryFlushInFlight || _pendingTelemetry.isEmpty) {
      return;
    }
    final config = _config.valueOrNull;
    final secrets = _secrets.valueOrNull;
    if (config == null ||
        secrets == null ||
        !_supabaseRestClient.canInsert(config, secrets)) {
      return;
    }
    _telemetryFlushTimer?.cancel();
    _telemetryFlushInFlight = true;
    var ok = false;
    try {
      await _ensureFreshSupabaseToken();
      final freshSecrets = _secrets.valueOrNull ?? secrets;
      final batch = _pendingTelemetry
          .take(_telemetryBatchSize)
          .toList(growable: false);
      final error = await _supabaseRestClient.insertTelemetry(
        config: _config.valueOrNull ?? config,
        secrets: freshSecrets,
        events: batch,
      );
      ok = error == null;
      if (ok && _pendingTelemetry.isNotEmpty) {
        // The entries RPC is the durable source of truth. A snapshot is a
        // non-blocking ring-buffer aid for MCP session triage, never a reason
        // to retry and duplicate the already accepted entry batch.
        unawaited(
          _supabaseRestClient.insertTelemetrySnapshot(
            config: _config.valueOrNull ?? config,
            secrets: freshSecrets,
            events: batch,
            trigger:
                batch.any(
                  (event) => event.level == 'error' || event.level == 'fatal',
                )
                ? 'error'
                : 'interval',
            context: {
              'recording': _recorder.isRecording,
              'pending_outbox_count': _pendingTelemetry.length,
            },
          ),
        );
        _pendingTelemetry.removeRange(
          0,
          batch.length.clamp(0, _pendingTelemetry.length),
        );
        _telemetryFailureCount = 0;
        await _persistPendingTelemetry();
      }
    } finally {
      _telemetryFlushInFlight = false;
    }
    if (_pendingTelemetry.isNotEmpty) {
      _scheduleTelemetryFlush(
        delay: ok
            ? const Duration(milliseconds: 250)
            : _nextTelemetryRetryDelay(),
      );
    }
  }

  Duration _nextTelemetryRetryDelay() {
    _telemetryFailureCount = (_telemetryFailureCount + 1).clamp(1, 8).toInt();
    final seconds = 1 << _telemetryFailureCount;
    final boundedSeconds = seconds.clamp(2, 300).toInt();
    return Duration(
      seconds: boundedSeconds,
      milliseconds: _telemetryJitter.nextInt(1000),
    );
  }

  String _telemetryPlatform() {
    if (RuntimePlatform.isAndroid) {
      return 'android';
    }
    if (RuntimePlatform.isIOS) {
      return 'ios';
    }
    if (RuntimePlatform.isMacOS) {
      return 'macos';
    }
    if (RuntimePlatform.isWindows) {
      return 'windows';
    }
    if (RuntimePlatform.isLinux) {
      return 'linux';
    }
    return 'other';
  }

  void recordFlutterError(FlutterErrorDetails details) {
    _diagnostics.add(
      details.exceptionAsString(),
      level: 'error',
      event: 'flutter_error',
      stack: details.stack,
      details: {
        'exceptionType': details.exception.runtimeType.toString(),
        if (details.library != null) 'library': details.library,
        if (details.context != null) 'context': details.context.toString(),
      },
    );
  }

  void recordUnhandledError(
    Object error,
    StackTrace stack, {
    String event = 'unhandled_dart_error',
  }) {
    _diagnostics.add(
      error.toString(),
      level: 'fatal',
      event: event,
      stack: stack,
      details: {'exceptionType': error.runtimeType.toString()},
    );
  }

  Future<void> _persistSecrets(CloudSecrets secrets) async {
    if (_backendSessionKey != _sessionKey(_config.valueOrNull, secrets)) {
      _backendSession = null;
      _backendSessionKey = null;
    }
    await _settingsStore.saveSecrets(secrets);
    _secrets.add(secrets);
  }

  Future<void> _ensureSupabaseReady() async {
    await _ensureFreshSupabaseToken();
    final secrets = _secrets.valueOrNull;
    if (secrets == null || !secrets.hasSupabaseToken) {
      return;
    }
    try {
      final decision = await _refreshMfaChallengeState();
      if (decision != _MfaGateDecision.authorized) {
        return;
      }
    } catch (error) {
      _markMfaCheckFailed(error);
      return;
    }
    await _ensureDeviceRegistered();
    await _syncSupabaseDeviceAndEntitlements();
  }

  Future<String?> _syncPortableSettingsToSupabase(AppConfig config) async {
    final currentSecrets = _secrets.valueOrNull;
    if (currentSecrets == null || !currentSecrets.hasSupabaseToken) {
      return null;
    }
    await _ensureFreshSupabaseToken();
    final secrets = _secrets.valueOrNull;
    if (secrets == null || !secrets.hasSupabaseToken) {
      return 'Portable settings sync skipped because the Supabase session is unavailable.';
    }
    return _supabaseRestClient.upsertUserSettings(
      config: config,
      secrets: secrets,
    );
  }

  Future<void> _syncPortableSettingsFromSupabase() async {
    if (!_config.hasValue) {
      return;
    }
    await _ensureFreshSupabaseToken();
    final config = _config.value;
    final secrets = _secrets.valueOrNull;
    if (secrets == null || !secrets.hasSupabaseToken) {
      return;
    }
    final result = await _supabaseRestClient.fetchUserSettings(
      config: config,
      secrets: secrets,
    );
    if (result.error != null) {
      _diagnostics.add(result.error!);
      return;
    }
    final remote = result.settings;
    if (remote == null) {
      final error = await _syncPortableSettingsToSupabase(config);
      if (error != null) {
        _diagnostics.add(error);
      }
      return;
    }
    final merged = _supabaseRestClient.mergeUserSettings(config, remote);
    await saveConfig(merged);
  }

  /// Silently refreshes the Supabase access token when it is missing or near
  /// expiry, rotating the stored refresh token. De-duplicated so concurrent
  /// backend operations don't each spend (and invalidate) the rotating token.
  Future<void> _ensureFreshSupabaseToken() async {
    if (!_config.hasValue) {
      return;
    }
    if (await _enforceSessionReauthenticationPolicy()) {
      return;
    }
    final config = _config.value;
    final secrets = _secrets.valueOrNull;
    if (secrets == null ||
        !secrets.supabaseTokenNeedsRefresh() ||
        !config.hasSupabaseAuthConfig) {
      return;
    }
    if (!secrets.hasSupabaseRefreshToken) {
      final expiry = secrets.supabaseTokenExpiresAtUtc;
      if (expiry == null || !expiry.isAfter(DateTime.now().toUtc())) {
        await _invalidateSupabaseSession(
          message: 'Your secure session expired. Sign in again.',
        );
      }
      return;
    }
    final inFlight = _supabaseRefreshInFlight;
    if (inFlight != null) {
      await inFlight;
      return;
    }
    final future = _refreshSupabaseToken(config, secrets.supabaseRefreshToken);
    _supabaseRefreshInFlight = future;
    try {
      await future;
    } finally {
      _supabaseRefreshInFlight = null;
    }
  }

  /// Returns true after a 15-week session has been invalidated. At weeks 5 and
  /// 10, emits one visible reminder per checkpoint while short-lived JWTs keep
  /// rotating normally in the background.
  Future<bool> _enforceSessionReauthenticationPolicy() async {
    final secrets = _secrets.valueOrNull;
    final startedAt = secrets?.supabaseSessionStartedAtUtc;
    if (secrets == null || !secrets.hasSupabaseSession || startedAt == null) {
      return false;
    }
    final decision = evaluateSessionReauthentication(
      sessionStartedAtUtc: startedAt,
      lastReminderCheckpoint: secrets.supabaseReauthReminderCheckpointValue,
    );
    if (decision.expired) {
      await _invalidateSupabaseSession(
        message:
            decision.message ??
            'Your Sonus Auris session ended. Sign in again.',
      );
      return true;
    }
    if (decision.shouldWarn) {
      await _persistSecrets(
        secrets.copyWith(
          supabaseReauthReminderCheckpoint: decision.reminderCheckpoint
              .toString(),
        ),
      );
      _message.add(decision.message);
    }
    return false;
  }

  Future<void> _refreshSupabaseToken(
    AppConfig config,
    String refreshToken,
  ) async {
    try {
      final session = await _authClient.refreshSession(
        config: config,
        refreshToken: refreshToken,
      );
      final expectedUserId = (_secrets.valueOrNull?.supabaseUserId ?? '')
          .trim();
      if (expectedUserId.isNotEmpty &&
          session.userId.trim() != expectedUserId) {
        await _invalidateSupabaseSession(
          message:
              'Supabase returned a session for another account. Sign in again.',
        );
        _diagnostics.add(
          'Supabase refresh identity mismatch; the local session was cleared.',
        );
        return;
      }
      if (!session.hasPasswordlessFirstFactor) {
        await _invalidateSupabaseSession(
          message:
              'Supabase did not preserve passwordless sign-in. Sign in again.',
        );
        _diagnostics.add(
          'Supabase refresh lost passwordless AMR; the local session was cleared.',
        );
        return;
      }
      await _applySupabaseSession(session);
      _supabaseRefreshFailureCount = 0;
      _diagnostics.add('Supabase access token refreshed.');
    } catch (error) {
      _diagnostics.add(
        'Supabase token refresh failed: ${_describeError(error)}',
      );
      final current = _secrets.valueOrNull;
      final expiry = current?.supabaseTokenExpiresAtUtc;
      if (expiry == null || !expiry.isAfter(DateTime.now().toUtc())) {
        await _invalidateSupabaseSession(
          message: 'Your secure session expired. Sign in again.',
        );
      } else {
        _scheduleSupabaseTokenRefresh(failed: true);
      }
    }
  }

  /// Refresh before expiry even when the recorder is idle. This is particularly
  /// important on desktop, where the process can stay open for days without a
  /// user action that would otherwise call [_ensureFreshSupabaseToken].
  void _scheduleSupabaseTokenRefresh({bool failed = false}) {
    _supabaseRefreshTimer?.cancel();
    final secrets = _secrets.valueOrNull;
    if (secrets == null ||
        !secrets.hasSupabaseRefreshToken ||
        !_config.hasValue) {
      return;
    }
    final expiry = secrets.supabaseTokenExpiresAtUtc;
    if (expiry == null) {
      return;
    }
    final now = DateTime.now().toUtc();
    final target = expiry.subtract(const Duration(minutes: 2));
    final delay = failed
        ? _nextSupabaseRefreshRetryDelay()
        : target.isAfter(now)
        ? target.difference(now)
        : const Duration(seconds: 5);
    _supabaseRefreshTimer = Timer(delay, () {
      unawaited(_ensureFreshSupabaseToken());
    });
  }

  Duration _nextSupabaseRefreshRetryDelay() {
    _supabaseRefreshFailureCount = (_supabaseRefreshFailureCount + 1)
        .clamp(1, 6)
        .toInt();
    final seconds = (1 << _supabaseRefreshFailureCount).clamp(5, 300).toInt();
    return Duration(
      seconds: seconds,
      milliseconds: _telemetryJitter.nextInt(1000),
    );
  }

  Future<void> refreshSupabaseSessionForAppResume() async {
    await _ensureSupabaseReady();
    if (accountStatusValue.mfaEnrollmentRequired ||
        accountStatusValue.mfaRequired ||
        accountStatusValue.mfaCheckFailed) {
      return;
    }
    _connectTelemetryRealtime();
    _connectDevicePresence();
    _scheduleSupabaseTokenRefresh();
  }

  /// Registers the device with the backend once a Supabase session exists and no
  /// device token is held yet. De-duplicated so concurrent callers share one
  /// in-flight request.
  Future<void> _ensureDeviceRegistered() async {
    if (!_config.hasValue) {
      return;
    }
    final config = _config.value;
    final secrets = _secrets.valueOrNull ?? const CloudSecrets();
    if (config.backendBaseUrl.trim().isEmpty ||
        !secrets.hasSupabaseToken ||
        secrets.hasBackendDeviceToken) {
      return;
    }
    final inFlight = _deviceRegistrationInFlight;
    if (inFlight != null) {
      await inFlight;
      return;
    }
    final future = _registerDevice(config, secrets);
    _deviceRegistrationInFlight = future;
    try {
      await future;
    } finally {
      _deviceRegistrationInFlight = null;
    }
  }

  Future<void> _registerDevice(AppConfig config, CloudSecrets secrets) async {
    try {
      final registration = await _backendClient.registerDevice(
        config: config,
        secrets: secrets,
        platform: _platformName(),
        installId: config.deviceId,
        consentVersion: kConsentVersion,
      );
      if (registration.deviceToken.trim().isEmpty) {
        return;
      }
      final updated = (_secrets.valueOrNull ?? secrets).copyWith(
        backendDeviceToken: registration.deviceToken.trim(),
      );
      await _persistSecrets(updated);
      _diagnostics.add('Device registered with backend.');
      requestUploadDrain();
    } catch (error) {
      _diagnostics.add('Device registration failed: ${_describeError(error)}');
    }
  }

  String _platformName() {
    if (RuntimePlatform.isIOS) {
      return 'ios';
    }
    if (RuntimePlatform.isAndroid) {
      return 'android';
    }
    if (RuntimePlatform.isMacOS) {
      return 'macos';
    }
    return 'other';
  }

  String _describeError(Object error) {
    if (error is StateError) {
      return error.message;
    }
    if (error is FormatException) {
      return error.message;
    }
    return error.toString();
  }

  /// Watch the accelerometer while recording (when enabled) and, on a detected
  /// impact, remind the user the app is still capturing — the dashcam-style
  /// "you were recording when this happened" cue. Best-effort: a sensor that
  /// never streams (no native support / permission) simply never fires.
  void _startCollisionMonitoring() {
    if (!_config.hasValue || !_config.value.collisionRemindersEnabled) {
      return;
    }
    unawaited(_collisionSubscription?.cancel());
    _collisionSubscription = _collisionSensors
        .collisions(sensitivityG: _config.value.collisionSensitivityG)
        .listen(
          _onCollision,
          onError: (Object error) =>
              _diagnostics.add('Collision sensor error: $error'),
        );
  }

  Future<void> _stopCollisionMonitoring() async {
    final subscription = _collisionSubscription;
    _collisionSubscription = null;
    await subscription?.cancel();
  }

  void _onCollision(CollisionEvent event) {
    if (!_recorder.isRecording) {
      return;
    }
    _diagnostics.add(
      'Collision detected (${event.peakG.toStringAsFixed(1)}g); '
      'reminding that capture is live.',
    );
    unawaited(
      _feedback.say(
        'Sonus Auris is recording. A possible impact was detected.',
        force: true,
      ),
    );
    _message.add(
      'Possible collision detected — Sonus Auris is still recording.',
    );
    // Also surface the dashcam-style cues that work when the phone is pocketed
    // or muted for speech: an audible ding plus a system notification.
    unawaited(_showCollisionCaptureCues());
  }

  Future<void> _showCollisionCaptureCues() async {
    try {
      await Future.wait([
        _feedback.ding(),
        _localNotifications.showPossibleCollision(),
      ]);
    } catch (error) {
      _diagnostics.add('Collision reminder failed: $error');
    }
  }

  CaptureLifecycleSnapshot get captureLifecycle => _captureLifecycle.value;

  CaptureTransition _transitionCapture(CaptureEvent event) {
    final transition = CaptureLifecycleMachine.transition(
      _captureLifecycle.value,
      event,
    );
    if (transition.after != _captureLifecycle.value) {
      _captureLifecycle.add(transition.after);
    }
    _isStarting.add(
      transition.after.phase == CapturePhase.starting ||
          transition.after.phase == CapturePhase.restarting,
    );
    _diagnostics.add(
      'Capture lifecycle ${event.kind.name}: '
      '${transition.before.phase.name} -> ${transition.after.phase.name} '
      '(${transition.disposition.name}; generation '
      '${transition.after.generation}).',
    );
    return transition;
  }

  Future<void> _requestCapture(
    CaptureEvent event, {
    bool scheduleInitiated = false,
    bool preserveAuthenticationResume = false,
    bool announceRestart = false,
    bool showRejection = true,
  }) {
    final transition = _transitionCapture(event);
    final effect = transition.effect;
    if (effect == null) {
      if (showRejection &&
          transition.disposition == CaptureTransitionDisposition.rejected) {
        _message.add(transition.reason);
      }
      return Future<void>.value();
    }

    final pending = _captureEffectTail.then(
      (_) => _executeCaptureEffect(
        effect,
        scheduleInitiated: scheduleInitiated,
        preserveAuthenticationResume: preserveAuthenticationResume,
        announceRestart: announceRestart,
      ),
    );
    // _executeCaptureEffect converts every environmental failure into a state
    // transition, so this tail remains usable for later compensating effects.
    _captureEffectTail = pending;
    return pending;
  }

  Future<void> _executeCaptureEffect(
    CaptureEffect effect, {
    required bool scheduleInitiated,
    required bool preserveAuthenticationResume,
    required bool announceRestart,
  }) async {
    try {
      switch (effect.kind) {
        case CaptureEffectKind.startCapture:
          if (effect.operation == CaptureOperation.recover) {
            // An interruption can leave a plugin stream in an unknown state.
            // Reconcile it to stopped before recovery; only the generation-
            // checked recovery completion may publish Recording again.
            final wasScheduleOwned = _scheduleStartedRecording;
            await _stopCaptureSideEffects(
              preserveAuthenticationResume: true,
              emitMessage: false,
              clearScheduleOwnership: false,
            );
            await _startCaptureSideEffects(
              scheduleInitiated: scheduleInitiated || wasScheduleOwned,
              emitMessage: false,
            );
          } else {
            await _startCaptureSideEffects(
              scheduleInitiated: scheduleInitiated,
            );
          }
        case CaptureEffectKind.stopCapture:
          await _stopCaptureSideEffects(
            preserveAuthenticationResume: preserveAuthenticationResume,
          );
        case CaptureEffectKind.restartCapture:
          if (announceRestart) {
            await _feedback.say('Restarting recording', force: true);
          }
          final wasScheduleOwned = _scheduleStartedRecording;
          await _stopCaptureSideEffects(
            preserveAuthenticationResume: true,
            emitMessage: false,
            clearScheduleOwnership: false,
          );
          await _startCaptureSideEffects(
            scheduleInitiated: wasScheduleOwned,
            emitMessage: false,
          );
          _message.add('Recording restarted.');
      }
      final completion = _transitionCapture(
        CaptureEvent.operationSucceeded(effect.operationId),
      );
      if (completion.disposition == CaptureTransitionDisposition.stale) {
        _diagnostics.add(
          'Ignored stale ${effect.operation.name} completion '
          '${effect.operationId}; a newer capture operation is authoritative.',
        );
      }
    } on _CaptureEffectFailure catch (error) {
      _transitionCapture(
        CaptureEvent.operationFailed(
          effect.operationId,
          reason: error.message,
          retryable: error.retryable,
        ),
      );
      _message.add(error.message);
    } catch (error) {
      final reason = 'Capture ${effect.operation.name} failed: $error';
      _transitionCapture(
        CaptureEvent.operationFailed(
          effect.operationId,
          reason: reason,
          retryable:
              effect.operation == CaptureOperation.start ||
              effect.operation == CaptureOperation.restart ||
              effect.operation == CaptureOperation.resume ||
              effect.operation == CaptureOperation.recover,
        ),
      );
      _message.add(reason);
    }
  }

  Future<void> startRecording({bool scheduleInitiated = false}) async {
    if (!_captureAuthPolicy.mayRecord) {
      _message.add(
        'Sign in and complete phone or authenticator verification before starting recording.',
      );
      return;
    }
    if (!hasValidRecordingConsent) {
      _message.add(
        'Accept the microphone recording disclosure before starting capture.',
      );
      return;
    }
    final event = _captureLifecycle.value.capabilities.canRecover
        ? const CaptureEvent.recoveryRequested()
        : const CaptureEvent.startRequested();
    await _requestCapture(event, scheduleInitiated: scheduleInitiated);
  }

  Future<void> _startCaptureSideEffects({
    required bool scheduleInitiated,
    bool emitMessage = true,
  }) async {
    // Any start — manual, voice, or scheduled — supersedes a pending pause.
    _cancelPendingPauseResume();
    // Ownership: a manual start clears schedule ownership, a schedule-driven
    // start claims it. Only a schedule-owned session is auto-stopped at a window
    // barrier (see [_applyScheduleState]).
    _scheduleStartedRecording = scheduleInitiated;
    _diagnostics.add('Start recording requested.');
    _consentRequest.add(null);
    String? backgroundError;
    var recorderMayBeActive = false;
    try {
      backgroundError = await _backgroundCaptureService.start();
      if (backgroundError != null) {
        _diagnostics.add(backgroundError);
      }
      if (!_captureAuthPolicy.mayRecord) {
        throw const _CaptureEffectFailure(
          'Recorder start cancelled because authentication ended.',
          retryable: false,
        );
      }
      _diagnostics.add('Starting PCM microphone stream.');
      await _recorder.start(_config.value);
      recorderMayBeActive = true;
      if (!_captureAuthPolicy.mayRecord) {
        throw const _CaptureEffectFailure(
          'Recorder stopped because authentication ended during startup.',
          retryable: false,
        );
      }
      // Capture is live: from here a dropped stream should be auto-resumed.
      if (_captureAuthPolicy.resumePending) {
        _captureAuthPolicy.resumedSuccessfully();
        await _persistCaptureAuthenticationPolicy();
      }
      _diagnostics.add('PCM microphone stream started.');
      _startCollisionMonitoring();
      unawaited(_feedback.say('Recording started'));
      if (emitMessage) {
        _message.add(
          backgroundError == null
              ? 'Recording started.'
              : 'Recording started locally. $backgroundError',
        );
      }
    } catch (error) {
      _diagnostics.add('Recorder start failed: $error.');
      final cleanupFailures = <String>[];
      try {
        await _stopCollisionMonitoring();
      } catch (cleanupError) {
        _diagnostics.add('Collision monitor cleanup failed: $cleanupError.');
      }
      if (recorderMayBeActive || _recorder.isRecording) {
        try {
          await _recorder.stop();
        } catch (cleanupError) {
          cleanupFailures.add('recorder cleanup failed: $cleanupError');
        }
      }
      try {
        await _backgroundCaptureService.stop();
      } catch (cleanupError) {
        cleanupFailures.add('background cleanup failed: $cleanupError');
      }
      try {
        await _updateContextTriggers();
      } catch (cleanupError) {
        _diagnostics.add('Context trigger recovery failed: $cleanupError.');
      }
      final base = error is _CaptureEffectFailure
          ? error.message
          : error.toString();
      final message = cleanupFailures.isEmpty
          ? base
          : '$base ${cleanupFailures.join('; ')}.';
      throw _CaptureEffectFailure(
        message,
        retryable:
            cleanupFailures.isEmpty &&
            (error is! _CaptureEffectFailure || error.retryable),
      );
    }
    // Recording is live — pause context sources while we capture.
    try {
      await _updateContextTriggers();
    } catch (error) {
      _diagnostics.add('Context trigger update failed after start: $error.');
    }
  }

  Future<void> stopRecording() =>
      _stopRecording(preserveAuthenticationResume: false);

  Future<void> _stopRecording({required bool preserveAuthenticationResume}) =>
      _requestCapture(
        const CaptureEvent.stopRequested(),
        preserveAuthenticationResume: preserveAuthenticationResume,
      );

  Future<void> _stopCaptureSideEffects({
    required bool preserveAuthenticationResume,
    bool emitMessage = true,
    bool clearScheduleOwnership = true,
  }) async {
    final failures = <String>[];
    if (!preserveAuthenticationResume) {
      _captureAuthPolicy.stoppedExplicitly();
      try {
        await _persistCaptureAuthenticationPolicy();
      } catch (error) {
        failures.add('capture intent persistence failed: $error');
      }
    }
    _diagnostics.add('Stop recording requested.');
    // An explicit stop supersedes a pending pause auto-resume.
    _cancelPendingPauseResume();
    if (clearScheduleOwnership) {
      _scheduleStartedRecording = false;
    }
    try {
      await _stopCollisionMonitoring();
    } catch (error) {
      _diagnostics.add('Collision monitor stop failed: $error.');
    }
    try {
      await _recorder.stop();
      _diagnostics.add('PCM microphone stream stopped.');
    } catch (error) {
      failures.add('recorder stop failed: $error');
      _diagnostics.add('Recorder stop failed: $error.');
    }
    try {
      await _backgroundCaptureService.stop();
    } catch (error) {
      failures.add('background service stop failed: $error');
    }
    unawaited(_feedback.say('Recording stopped'));
    if (emitMessage) {
      _message.add(
        failures.isEmpty
            ? 'Recording stopped.'
            : 'Recording stop needs attention: ${failures.join('; ')}',
      );
    }
    _diagnostics.add('Stop recording completed.');
    requestUploadDrain();
    // Idle again — if we're still inside a window, re-arm context sources so a
    // later event can offer to resume.
    try {
      await _updateContextTriggers();
    } catch (error) {
      _diagnostics.add('Context trigger update failed after stop: $error.');
    }
    if (failures.isNotEmpty) {
      throw _CaptureEffectFailure(
        'Recording stop needs attention: ${failures.join('; ')}',
        retryable: false,
      );
    }
  }

  void _cancelPendingPauseResume() {
    _pauseResumeTimer?.cancel();
    _pauseResumeTimer = null;
    _pauseResumeAtUtc = null;
  }

  /// Temporarily stops capture and auto-resumes after [duration]. This is the
  /// "pause recording for ten minutes" voice command's executor, but is also
  /// callable from UI. A manual start or stop during the pause cancels the
  /// scheduled resume.
  Future<void> pauseRecordingFor(Duration duration) async {
    _cancelPendingPauseResume();
    await _requestCapture(
      const CaptureEvent.pauseRequested(),
      preserveAuthenticationResume: true,
    );
    if (_captureLifecycle.value.phase != CapturePhase.paused) {
      return;
    }
    final resumeAt = DateTime.now().toUtc().add(duration);
    _pauseResumeAtUtc = resumeAt;
    _pauseResumeTimer = Timer(duration, () {
      _pauseResumeTimer = null;
      _pauseResumeAtUtc = null;
      _diagnostics.add('Pause elapsed; resuming recording.');
      unawaited(_resumeRecording());
    });
    _diagnostics.add(
      'Recording paused until ${resumeAt.toIso8601String()} '
      '(${duration.inSeconds}s).',
    );
    _message.add(
      'Recording paused; resuming automatically in '
      '${describeSpokenDuration(duration.inSeconds)}.',
    );
  }

  Future<void> _resumeRecording() async {
    if (!_captureAuthPolicy.mayRecord || !hasValidRecordingConsent) {
      await _requestCapture(
        const CaptureEvent.stopRequested(),
        preserveAuthenticationResume: false,
        showRejection: false,
      );
      _message.add(
        'Recording remains paused until authentication and consent are valid.',
      );
      return;
    }
    await _requestCapture(
      const CaptureEvent.resumeRequested(),
      preserveAuthenticationResume: true,
    );
  }

  /// Android's microphone permission is "while in use"; recent Android versions
  /// do not reliably allow a microphone foreground service to be created from a
  /// fully background/killed state. Once the user arms a schedule, keep a
  /// foreground service alive in a truthful standby mode so the in-app schedule
  /// timer can open the mic exactly at the declared windows.
  Future<void> _syncScheduleForegroundService(
    RecordingSchedule schedule,
  ) async {
    if (_recorder.isRecording) {
      return;
    }
    if (!schedule.enabled || !schedule.hasAnyWindows) {
      await _backgroundCaptureService.stop();
      return;
    }
    final error = await _backgroundCaptureService.start(
      mode: BackgroundCaptureMode.scheduleStandby,
    );
    if (error != null) {
      _diagnostics.add(error);
      _message.add(
        'Scheduled recording is armed, but Android background protection is not active: $error',
      );
    }
  }

  /// Battery-friendly voice profile (16 kHz) vs. the music-grade high-fidelity
  /// profile (48 kHz). The capture rate is what the mic stream opens at.
  static const int mediumQualitySampleRate = 16000;
  static const int highQualitySampleRate = 48000;

  /// True when capture is running at the high-fidelity profile.
  bool get isHighQualityRecording =>
      _config.hasValue && _config.value.sampleRate >= highQualitySampleRate;

  /// Switches between the medium (voice) and high (music-grade) capture
  /// profiles, speaks a confirmation prompt, and — when capture is live —
  /// hands capture to a parallel recorder so the new sample rate takes effect
  /// without first closing the live stream.
  Future<void> setHighQualityRecording(bool enabled) async {
    if (!_config.hasValue) {
      return;
    }
    final target = enabled ? highQualitySampleRate : mediumQualitySampleRate;
    final current = _config.value;
    if (current.sampleRate == target) {
      return;
    }
    await saveConfig(current.copyWith(sampleRate: target));
    await _feedback.say(
      enabled
          ? 'Switching to high quality recording'
          : 'Switching back to medium quality recording',
      force: true,
    );
  }

  /// Convenience for a single toggle button.
  Future<void> toggleHighQualityRecording() =>
      setHighQualityRecording(!isHighQualityRecording);

  /// Keeps full-fidelity storage active after a configured phrase, rolls a
  /// fresh high-quality segment immediately, and restores the prior capture
  /// profile when the window expires.
  Future<void> _activatePhraseQualityBoost({
    required KeywordMatch match,
  }) async {
    if (!_config.hasValue) {
      return;
    }
    final minutes = _config.value.keywordQualityBoostMinutes.clamp(15, 360);
    final duration = Duration(minutes: minutes);
    _recorder.forceHighQualityFor(duration);
    _phraseQualityTimer?.cancel();
    _phraseRestoreSampleRate ??= _config.value.sampleRate;

    final current = _config.value;
    if (current.effectiveCaptureSampleRate < highQualitySampleRate) {
      _phraseChangedSampleRate = true;
      await saveConfig(current.copyWith(sampleRate: highQualitySampleRate));
    }
    await _feedback.ding();
    _message.add(
      '${match.isSafeWord ? 'Safety word' : 'Keyword'} heard. '
      'High-quality recording is active for $minutes minutes.',
    );
    _phraseQualityTimer = Timer(
      duration,
      () => unawaited(_endPhraseQualityBoost()),
    );
  }

  Future<void> _endPhraseQualityBoost() async {
    _phraseQualityTimer?.cancel();
    _phraseQualityTimer = null;
    _recorder.clearForcedHighQuality();
    final restoreRate = _phraseRestoreSampleRate;
    _phraseRestoreSampleRate = null;
    if (!_phraseChangedSampleRate || restoreRate == null || !_config.hasValue) {
      _phraseChangedSampleRate = false;
      return;
    }
    _phraseChangedSampleRate = false;
    final current = _config.value;
    if (current.sampleRate != highQualitySampleRate) {
      return;
    }
    await saveConfig(current.copyWith(sampleRate: restoreRate));
    _message.add('Phrase quality window ended; normal quality restored.');
  }

  /// Stops and immediately restarts capture — to roll a fresh segment or apply a
  /// new capture profile. Speaks a "Restarting recording" cue unless [announce]
  /// is false (e.g. when a quality switch already announced the change).
  Future<void> restartRecording({bool announce = true}) async {
    _diagnostics.add('Restart recording requested.');
    await _requestCapture(
      const CaptureEvent.restartRequested(),
      preserveAuthenticationResume: true,
      announceRestart: announce,
    );
  }

  /// Restarts capture after the recorder reports an interruption/stall it could
  /// not resume itself. Silent (no spoken cue, no schedule-ownership change) and
  /// rate-limited so a device that genuinely cannot record does not spin.
  Future<void> _handleAutoResume(String reason) async {
    final lifecycle = _captureLifecycle.value;
    if (!lifecycle.intendsCapture || _autoResuming) {
      return;
    }
    final now = DateTime.now();
    _recentAutoResumes.removeWhere(
      (t) => now.difference(t) > const Duration(seconds: 60),
    );
    if (_recentAutoResumes.length >= _maxAutoResumesPerMinute) {
      if (_captureLifecycle.value.phase == CapturePhase.recording) {
        _transitionCapture(
          CaptureEvent.captureInterrupted(reason: reason, retryable: false),
        );
      }
      await _requestCapture(
        const CaptureEvent.stopRequested(),
        preserveAuthenticationResume: true,
        showRejection: false,
      );
      _diagnostics.add(
        'Auto-resume suppressed after '
        '${_recentAutoResumes.length} attempts in 60s ($reason).',
      );
      _message.add(
        'Recording stopped after repeated interruptions. Tap Record to retry.',
      );
      return;
    }
    _recentAutoResumes.add(now);
    _autoResuming = true;
    _diagnostics.add('Auto-resuming capture ($reason).');
    try {
      if (_captureLifecycle.value.phase == CapturePhase.recording) {
        _transitionCapture(
          CaptureEvent.captureInterrupted(reason: reason, retryable: true),
        );
      }
      await _requestCapture(
        const CaptureEvent.recoveryRequested(),
        preserveAuthenticationResume: true,
        showRejection: false,
      );
    } catch (error) {
      _diagnostics.add('Auto-resume restart failed: $error.');
    } finally {
      _autoResuming = false;
    }
  }

  Future<void> playLocalWindow() async {
    await _playback.playSegments(_segments.value);
  }

  /// Play a chosen wall-clock window across the rolling buffer, optionally looping.
  Future<void> playRange({
    required DateTime startUtc,
    required DateTime endUtc,
    bool loop = false,
  }) async {
    await _playback.playRange(_segments.value, startUtc, endUtc, loop: loop);
  }

  /// Earliest local audio currently available (for the playback range picker),
  /// or null when nothing is buffered yet.
  DateTime? get earliestLocalSegmentUtc {
    final locals = _segments.value.where((s) => s.localPath != null).toList();
    if (locals.isEmpty) {
      return null;
    }
    return locals
        .map((s) => s.startedAtUtc)
        .reduce((a, b) => a.isBefore(b) ? a : b);
  }

  Future<void> pausePlayback() => _playback.pause();

  Future<void> stopPlayback() => _playback.stop();

  /// Play one segment on its own — what tapping a row in the clip list does.
  Future<void> playSegment(RecordingSegment segment) async {
    await _playback.playSegment(segment);
  }

  /// Scrub to a position on the stitched playback timeline.
  Future<void> seekPlayback(Duration position) => _playback.seek(position);

  /// Resume after a pause. Distinct from the `play*` methods, which each build
  /// a new playlist.
  Future<void> resumePlayback() => _playback.resume();

  /// Segment id at [index] on the current playback timeline, or null when there
  /// is no such entry — lets the clip list mark the row that is playing.
  String? playbackSegmentIdAt(int? index) {
    if (index == null) {
      return null;
    }
    final entries = _playback.timeline.entries;
    if (index < 0 || index >= entries.length) {
      return null;
    }
    return entries[index].segmentId;
  }

  Future<void> saveRangePermanently({
    required DateTime startedAtUtc,
    required DateTime endedAtUtc,
  }) async {
    if (!_config.hasValue || !_secrets.hasValue) {
      return;
    }
    final rangeStart = startedAtUtc.toUtc();
    final rangeEnd = endedAtUtc.toUtc();
    if (!rangeEnd.isAfter(rangeStart)) {
      _message.add('End timestamp must be after start timestamp.');
      return;
    }
    await _ensureFreshSupabaseToken();
    await _ensureDeviceRegistered();
    final config = _config.value;
    final secrets = _secrets.value;
    final useBackend =
        config.cloudProvider != CloudProvider.s3 &&
        _backendClient.canUseBackend(config, secrets);
    final useDirectS3 =
        config.cloudProvider == CloudProvider.s3 &&
        config.s3TargetReady &&
        secrets.hasS3Credentials;
    if (!useBackend && !useDirectS3) {
      _message.add(
        config.cloudProvider == CloudProvider.s3
            ? 'S3 bucket, region, access key, and secret key are required before permanent save can run.'
            : '${config.cloudProvider.label} permanent save requires the sound recorder backend URL and device token.',
      );
      return;
    }
    final matching =
        (await _segmentIndex.loadSegments())
            .where(
              (segment) =>
                  segment.endedAtUtc.isAfter(rangeStart) &&
                  segment.startedAtUtc.isBefore(rangeEnd),
            )
            .toList()
          ..sort((a, b) => a.startedAtUtc.compareTo(b.startedAtUtc));
    if (matching.isEmpty) {
      _message.add('No indexed segments overlap that range.');
      return;
    }
    final unsaved = matching
        .where((segment) => !segment.isPermanentlySaved)
        .toList();
    if (unsaved.isEmpty) {
      _message.add('That range is already permanently saved.');
      return;
    }
    _diagnostics.add(
      'Permanent save requested for ${unsaved.length} segment(s).',
    );
    if (useBackend) {
      await _saveRangeViaBackend(
        config: config,
        secrets: secrets,
        rangeStart: rangeStart,
        rangeEnd: rangeEnd,
        segments: unsaved,
      );
    } else {
      await _saveRangeViaS3(
        config: config,
        secrets: secrets,
        segments: unsaved,
      );
    }
    // A permanent save is an explicit user action — the moment to add any songs
    // heard in that range to the user's private Spotify playlist (opt-in).
    await _publishSpotifyMemoriesForRange(
      config: config,
      secrets: secrets,
      rangeStart: rangeStart,
      rangeEnd: rangeEnd,
    );
    await _enforceRetention();
  }

  /// Adds songs Shazam recognised in a saved range to the user's private Spotify
  /// "memories" playlist, de-duplicated. Opt-in and best-effort.
  Future<void> _publishSpotifyMemoriesForRange({
    required AppConfig config,
    required CloudSecrets secrets,
    required DateTime rangeStart,
    required DateTime rangeEnd,
  }) async {
    if (!_memoryPublisher.wantsSpotify(config, secrets)) {
      return;
    }
    final songs = _recognisedSongsInRange(rangeStart, rangeEnd);
    if (songs.isEmpty) {
      return;
    }
    try {
      final result = await _memoryPublisher.publishRecognisedSongs(
        config: config,
        secrets: secrets,
        recognisedSongs: songs,
      );
      if (result.didAnything) {
        _message.add(result.notes.join(' '));
        await _feedback.say('Added to your Spotify memories', force: true);
      }
    } catch (error) {
      _diagnostics.add('Spotify memory publish failed: $error');
    }
  }

  /// Concatenates the local plaintext WAV segments in a saved range into a single
  /// WAV for upload. Returns null when no local audio is available (e.g. the
  /// clip has already rolled off the device). Local files are plaintext —
  /// encryption only happens on the way to the cloud.
  Future<Uint8List?> _assembleClipWav(List<RecordingSegment> segments) async {
    final pcm = BytesBuilder(copy: false);
    var sampleRate = 0;
    var channels = 1;
    for (final segment in segments) {
      final path = segment.localPath;
      if (path == null) {
        continue;
      }
      final file = File(path);
      if (!await file.exists()) {
        continue;
      }
      final bytes = await file.readAsBytes();
      if (bytes.length <= 44) {
        continue; // header-only / empty
      }
      pcm.add(bytes.sublist(44)); // strip the 44-byte WAV header, keep PCM
      if (segment.sampleRate > 0) {
        sampleRate = segment.sampleRate;
      }
      if (segment.channels > 0) {
        channels = segment.channels;
      }
    }
    final pcmBytes = pcm.toBytes();
    if (pcmBytes.isEmpty || sampleRate == 0) {
      return null;
    }
    return wavBytesFromPcm16(pcmBytes, sampleRate, channels);
  }

  /// Distinct songs Shazam recognised within the saved range, newest first.
  List<RecognisedSong> _recognisedSongsInRange(
    DateTime rangeStart,
    DateTime rangeEnd,
  ) {
    final out = <RecognisedSong>[];
    final seen = <String>{};
    for (final detection in _detectionsList.value) {
      if (detection.kind != AcousticDetectionKind.music) {
        continue;
      }
      if (!detection.startedAtUtc.isBefore(rangeEnd) ||
          !detection.endedAtUtc.isAfter(rangeStart)) {
        continue;
      }
      final title = (detection.details['title'] as String?)?.trim() ?? '';
      if (title.isEmpty) {
        continue;
      }
      final artist = (detection.details['artist'] as String?)?.trim();
      final key = '$title|${artist ?? ''}'.toLowerCase();
      if (seen.add(key)) {
        out.add(RecognisedSong(title: title, artist: artist));
      }
    }
    return out;
  }

  // --- Music account linking (SoundCloud / Spotify) -------------------------

  bool get isSpotifyLinked => _secrets.valueOrNull?.hasSpotifyToken ?? false;
  bool get isSoundCloudLinked =>
      _secrets.valueOrNull?.hasSoundCloudToken ?? false;

  Future<void> linkSpotify() => _linkMusic(
    label: 'Spotify',
    config: MusicOAuthService.spotify(
      clientId: MusicOAuthConstants.spotifyClientId,
      redirectUri: MusicOAuthConstants.redirectUri,
    ),
    apply: (secrets, tokens) => secrets.copyWith(
      spotifyAccessToken: tokens.accessToken,
      spotifyRefreshToken: tokens.refreshToken ?? '',
    ),
  );

  Future<void> linkSoundCloud() => _linkMusic(
    label: 'SoundCloud',
    config: MusicOAuthService.soundCloud(
      clientId: MusicOAuthConstants.soundCloudClientId,
      redirectUri: MusicOAuthConstants.redirectUri,
    ),
    apply: (secrets, tokens) => secrets.copyWith(
      soundCloudAccessToken: tokens.accessToken,
      soundCloudRefreshToken: tokens.refreshToken ?? '',
    ),
  );

  Future<void> unlinkSpotify() async {
    if (!_secrets.hasValue) return;
    await saveSecrets(_secrets.value.withoutSpotify());
    _message.add('Spotify unlinked.');
  }

  Future<void> unlinkSoundCloud() async {
    if (!_secrets.hasValue) return;
    await saveSecrets(_secrets.value.withoutSoundCloud());
    _message.add('SoundCloud unlinked.');
  }

  /// Shared OAuth-with-PKCE link flow: build the URL, run the browser leg,
  /// verify state, exchange the code, and persist the tokens via [apply].
  Future<void> _linkMusic({
    required String label,
    required OAuthProviderConfig config,
    required CloudSecrets Function(CloudSecrets, OAuthTokens) apply,
  }) async {
    if (!config.isConfigured) {
      _message.add(
        '$label isn\'t configured in this build (missing client id).',
      );
      return;
    }
    if (!_secrets.hasValue) {
      _message.add('Sign in before linking $label.');
      return;
    }
    try {
      final pkce = _musicOAuthService.generatePkce();
      final state = _musicOAuthService.randomState();
      final url = _musicOAuthService.buildAuthorizeUrl(
        config: config,
        state: state,
        codeChallenge: pkce.challenge,
      );
      final redirect = await _oauthBrowser.authorize(
        url: url,
        callbackScheme: MusicOAuthConstants.callbackScheme,
      );
      if (redirect == null) {
        _message.add('$label linking was cancelled.');
        return;
      }
      if (redirect.queryParameters['state'] != state) {
        _message.add('$label linking failed: state mismatch.');
        return;
      }
      final code = redirect.queryParameters['code'];
      if (code == null || code.isEmpty) {
        _message.add('$label linking failed: no authorization code.');
        return;
      }
      final tokens = await _musicOAuthService.exchangeCode(
        config: config,
        code: code,
        codeVerifier: pkce.verifier,
      );
      if (tokens == null) {
        _message.add('$label linking failed: token exchange error.');
        return;
      }
      await saveSecrets(apply(_secrets.value, tokens));
      _message.add('$label linked.');
    } catch (error) {
      _message.add('$label linking failed: ${_describeError(error)}');
    }
  }

  Future<void> sendManualAlert() {
    return _sendAlertForEvent(
      AudioTriggerEvent(
        type: AudioTriggerType.manual,
        occurredAtUtc: DateTime.now().toUtc(),
        captureSessionId: '',
        sampleIndex: 0,
      ),
      userVisible: true,
    );
  }

  /// In-app confirmation that capture is live: reports recording state and the
  /// current input level, and speaks it when verbal cues are enabled.
  Future<void> confirmRecording() async {
    final snapshot = _recorder.snapshots.value;
    final recording = _recorder.isRecording;
    final levelDb = snapshot.peakDb;
    if (recording) {
      final levelText = levelDb <= -120
          ? 'no input detected yet'
          : 'input level ${levelDb.toStringAsFixed(0)} dB';
      _message.add('Recording is active — $levelText.');
      await _feedback.say(
        levelDb > -50 ? 'Recording, sound detected' : 'Recording, but quiet',
      );
    } else {
      _message.add('Not recording. Press Start to begin capture.');
      await _feedback.say('Not recording');
    }
  }

  /// Validates that the backend is reachable and the device is registered, and
  /// refreshes the Supabase token, returning the context for a cloud-link call.
  Future<({AppConfig config, CloudSecrets secrets})?> _backendContext(
    String action, {
    bool quiet = false,
  }) async {
    if (!_config.hasValue || !_secrets.hasValue) {
      return null;
    }
    final config = _config.value;
    if (config.backendBaseUrl.trim().isEmpty ||
        !_secrets.value.hasBackendDeviceToken) {
      if (!quiet) {
        _message.add('Sign in and register the device before $action.');
      }
      return null;
    }
    await _ensureFreshSupabaseToken();
    return (config: config, secrets: _secrets.value);
  }

  Future<List<CloudConnection>> loadCloudConnections() async {
    final ctx = await _backendContext('viewing cloud links');
    if (ctx == null) {
      return const [];
    }
    final rows = await _backendClient.listCloudConnections(
      config: ctx.config,
      secrets: ctx.secrets,
    );
    return rows
        .map(CloudConnection.fromJson)
        .where((connection) => connection.id.isNotEmpty)
        .toList();
  }

  /// Mirrors the local direct-storage selection into the account connection
  /// ledger. Credentials remain exclusively in this device's secure store.
  Future<bool> syncDirectStorageConnection() async {
    if (!_config.hasValue || !_secrets.hasValue) {
      return false;
    }
    final localConfig = _config.value;
    final localSecrets = _secrets.value;
    if (!localConfig.s3TargetReady || !localSecrets.hasS3Credentials) {
      return false;
    }
    final ctx = await _backendContext('syncing direct storage', quiet: true);
    if (ctx == null) {
      _message.add(
        'S3/R2 is configured on this device. Sign in to add it to your '
        'account connection list.',
      );
      return false;
    }
    final provider = SoundRecorderBackendClient.directStorageProviderName(
      localConfig.s3Endpoint,
    );
    try {
      await _backendClient.registerClientManagedStorageConnection(
        config: ctx.config,
        secrets: ctx.secrets,
        provider: provider,
        displayName: localConfig.s3Bucket,
        folderPath: localConfig.s3Prefix,
      );
      _message.add(
        '${provider == 'cloudflare_r2' ? 'Cloudflare R2' : 'Amazon S3'} '
        'connected. Credentials remain only on this device.',
      );
      return true;
    } catch (error) {
      _message.add(
        'Direct storage is saved locally, but account sync failed: '
        '${_describeError(error)}',
      );
      return false;
    }
  }

  /// Removes account-level S3/R2 records while the caller separately clears
  /// device-local credentials.
  Future<void> unlinkDirectStorageConnections() async {
    final ctx = await _backendContext('removing direct storage', quiet: true);
    if (ctx == null) {
      return;
    }
    try {
      final connections = await loadCloudConnections();
      for (final connection in connections.where(
        (item) =>
            item.provider == 'amazon_s3' || item.provider == 'cloudflare_r2',
      )) {
        await _backendClient.revokeCloudConnection(
          config: ctx.config,
          secrets: ctx.secrets,
          connectionId: connection.id,
        );
      }
    } catch (error) {
      _message.add(
        'Local credentials were removed, but account connection cleanup '
        'failed: ${_describeError(error)}',
      );
    }
  }

  Future<List<InputDevice>> listInputDevices() => _recorder.listInputDevices();

  Future<void> selectInputDevice(String? deviceId) =>
      _recorder.selectInputDevice(deviceId);

  /// Links Apple iCloud (client-managed): the server records the destination and
  /// begins emitting copy jobs the device mirrors via [syncIcloudBackups].
  Future<bool> linkICloud() async {
    if (!await _icloudSyncService.isAvailable()) {
      _message.add(
        'iCloud is unavailable. Sign into iCloud and enable iCloud Drive '
        'for Sonus Auris, then try again.',
      );
      return false;
    }
    final ctx = await _backendContext('linking iCloud');
    if (ctx == null) {
      return false;
    }
    try {
      final start = CloudLinkStart.fromJson(
        await _backendClient.startCloudLink(
          config: ctx.config,
          secrets: ctx.secrets,
          provider: CloudProvider.iCloudDrive,
        ),
      );
      await _backendClient.completeCloudLink(
        config: ctx.config,
        secrets: ctx.secrets,
        provider: CloudProvider.iCloudDrive,
        state: start.state,
        clientManagedAcknowledged: true,
      );
      _message.add('iCloud linked. Recordings will mirror to your iCloud.');
      unawaited(syncIcloudBackups());
      return true;
    } catch (error) {
      _message.add('iCloud link failed: ${_describeError(error)}');
      return false;
    }
  }

  /// Starts a server-managed (Google Drive / OneDrive) link and returns the
  /// authorization details the UI shows the user to grant access.
  Future<CloudLinkStart?> startProviderLink(
    CloudProvider provider, {
    String? redirectUri,
  }) async {
    final ctx = await _backendContext('linking ${provider.label}');
    if (ctx == null) {
      return null;
    }
    try {
      return CloudLinkStart.fromJson(
        await _backendClient.startCloudLink(
          config: ctx.config,
          secrets: ctx.secrets,
          provider: provider,
          redirectUri: redirectUri,
        ),
      );
    } catch (error) {
      _message.add(
        'Starting ${provider.label} link failed: '
        '${_describeError(error)}',
      );
      return null;
    }
  }

  /// Runs a complete Google Drive, OneDrive, or Dropbox OAuth link inside a
  /// platform authentication session. Providers return to the backend's hosted
  /// HTTPS callback, which forwards the code into the app's custom scheme.
  Future<bool> linkCloudProvider(CloudProvider provider) async {
    if (provider == CloudProvider.iCloudDrive) {
      return linkICloud();
    }
    if (!provider.requiresBackend) {
      _message.add('${provider.label} does not use account linking.');
      return false;
    }
    final ctx = await _backendContext('linking ${provider.label}');
    if (ctx == null) {
      return false;
    }
    final redirect = hostedCloudOAuthRedirect(ctx.config.backendBaseUrl);
    if (redirect == null) {
      _message.add(
        '${provider.label} linking needs an HTTPS backend URL '
        '(or loopback HTTP for local development).',
      );
      return false;
    }
    try {
      final start = CloudLinkStart.fromJson(
        await _backendClient.startCloudLink(
          config: ctx.config,
          secrets: ctx.secrets,
          provider: provider,
          redirectUri: redirect.toString(),
        ),
      );
      final authorizationUrl = Uri.tryParse(start.authorizationUrl ?? '');
      if (authorizationUrl == null ||
          authorizationUrl.scheme != 'https' ||
          authorizationUrl.host.trim().isEmpty) {
        throw StateError('The provider authorization URL was invalid.');
      }
      final callback = await _oauthBrowser.authorize(
        url: authorizationUrl,
        callbackScheme: cloudOAuthCallbackScheme,
      );
      if (callback == null) {
        _message.add('${provider.label} linking was cancelled.');
        return false;
      }
      final code = authorizationCodeFromCloudOAuthCallback(
        callback,
        expectedState: start.state,
      );
      await _backendClient.completeCloudLink(
        config: ctx.config,
        secrets: ctx.secrets,
        provider: provider,
        state: start.state,
        authorizationCode: code,
        redirectUri: redirect.toString(),
      );
      _message.add('${provider.label} linked.');
      requestUploadDrain();
      return true;
    } catch (error) {
      _message.add('${provider.label} link failed: ${_describeError(error)}');
      return false;
    }
  }

  /// Completes a server-managed link with the authorization code the user pasted
  /// back after granting access in the browser.
  Future<bool> completeProviderLink({
    required CloudProvider provider,
    required String state,
    required String authorizationCode,
    String? redirectUri,
  }) async {
    final ctx = await _backendContext('linking ${provider.label}');
    if (ctx == null) {
      return false;
    }
    try {
      await _backendClient.completeCloudLink(
        config: ctx.config,
        secrets: ctx.secrets,
        provider: provider,
        state: state,
        authorizationCode: authorizationCode,
        redirectUri: redirectUri,
      );
      _message.add('${provider.label} linked.');
      requestUploadDrain();
      return true;
    } catch (error) {
      _message.add('${provider.label} link failed: ${_describeError(error)}');
      return false;
    }
  }

  Future<void> revokeCloudConnection(String connectionId) async {
    final ctx = await _backendContext('updating cloud links');
    if (ctx == null) {
      return;
    }
    try {
      await _backendClient.revokeCloudConnection(
        config: ctx.config,
        secrets: ctx.secrets,
        connectionId: connectionId,
      );
      _message.add('Cloud connection removed.');
    } catch (error) {
      _message.add('Removing connection failed: ${_describeError(error)}');
    }
  }

  /// Drains pending iCloud copy jobs through the native layer. Safe to call
  /// often; it no-ops when iCloud is unavailable or no linked iCloud
  /// destination has pending work.
  /// De-duplicated so overlapping callers (every upload drain triggers one)
  /// don't download and write the same jobs twice in parallel.
  Future<void> syncIcloudBackups() async {
    final inFlight = _icloudSyncInFlight;
    if (inFlight != null) {
      return inFlight;
    }
    final future = _syncIcloudBackups();
    _icloudSyncInFlight = future;
    try {
      await future;
    } finally {
      _icloudSyncInFlight = null;
    }
  }

  Future<void> _syncIcloudBackups() async {
    if (!_config.hasValue || !_secrets.hasValue) {
      return;
    }
    final config = _config.value;
    if (config.backendBaseUrl.trim().isEmpty ||
        !_secrets.value.hasBackendDeviceToken) {
      return;
    }
    // iCloud mirroring downloads each segment and writes it into the user's
    // iCloud container — a device-originated transfer, so honor the same gate.
    final gate = await _refreshTransferStatus();
    if (!gate.allowed) {
      _diagnostics.add('iCloud mirroring deferred: ${gate.detail ?? 'gated'}');
      return;
    }
    await _ensureFreshSupabaseToken();
    final result = await _icloudSyncService.syncPendingJobs(
      backendClient: _backendClient,
      config: config,
      secrets: _secrets.value,
    );
    if (result.skipped) {
      return;
    }
    if (result.error != null) {
      _diagnostics.add('iCloud sync: ${result.error}');
    } else if (result.completed > 0 || result.failed > 0) {
      _diagnostics.add(
        'iCloud sync: ${result.completed} copied, ${result.failed} failed.',
      );
    }
  }

  void requestUploadDrain() {
    if (!_uploadRequests.isClosed) {
      _uploadRequests.add(null);
    }
  }

  /// Re-evaluates the transfer gate and requests the existing upload drain. This
  /// action never modifies a local plaintext deadline.
  Future<void> retryPendingBackups() async {
    final pending = (_segments.valueOrNull ?? const <RecordingSegment>[])
        .where(
          (segment) =>
              segment.isLocal &&
              (segment.uploadStatus == SegmentUploadStatus.pending ||
                  segment.uploadStatus == SegmentUploadStatus.uploading ||
                  segment.uploadStatus == SegmentUploadStatus.failed),
        )
        .length;
    if (pending == 0) {
      _message.add('No local backups are waiting to retry.');
      return;
    }
    final config = _config.valueOrNull;
    if (config == null || !config.uploadEnabled) {
      _message.add(
        'Backup is disabled. The app-private deletion deadline did not change.',
      );
      return;
    }
    final gate = await _refreshTransferStatus();
    if (!gate.allowed) {
      _message.add(
        'Backup is still paused by the current power or network policy. The deletion deadline did not change.',
      );
      return;
    }
    requestUploadDrain();
    _message.add(
      'Retrying backup for $pending local ${pending == 1 ? 'copy' : 'copies'}. The deletion deadline did not change.',
    );
  }

  /// Runs the existing fail-closed retention cleanup immediately. The user-facing
  /// result is intentionally content-free and never includes paths or provider
  /// details.
  Future<void> runRetentionCleanupNow() async {
    try {
      await _enforceRetention();
      _message.add('Local retention cleanup completed.');
    } catch (_) {
      _diagnostics.add('Manual local retention cleanup failed.');
      _message.add(
        'Privacy cleanup could not complete. Restart Sonus Auris and try again.',
      );
    }
  }

  /// Exports one explicit user-controlled copy without changing the segment's
  /// upload state or app-private retention deadline.
  Future<void> exportLocalCopy(String segmentId) async {
    RecordingSegment? selected;
    for (final segment in _segments.valueOrNull ?? const <RecordingSegment>[]) {
      if (segment.id == segmentId) {
        selected = segment;
        break;
      }
    }
    if (selected == null || !selected.isLocal) {
      _message.add('This local copy is no longer available to export.');
      return;
    }
    final result = await _localExportService.exportSegment(selected);
    _message.add(result.message);
  }

  Future<void> clearMessage() async {
    _message.add(null);
  }

  Future<void> dispose() async {
    // 1. Stop listening before tearing down the sources these subscriptions
    //    read, so a late event can't fire into a half-disposed controller. The
    //    cancels are mutually independent — run them together.
    await Future.wait([
      _closedSegmentsSubscription?.cancel() ?? Future<void>.value(),
      _triggerSubscription?.cancel() ?? Future<void>.value(),
      _collisionSubscription?.cancel() ?? Future<void>.value(),
      _detectionsSubscription?.cancel() ?? Future<void>.value(),
      _uploadSubscription?.cancel() ?? Future<void>.value(),
      _resumeRequestsSubscription?.cancel() ?? Future<void>.value(),
      _transferConditionsSubscription?.cancel() ?? Future<void>.value(),
      _diagnosticTelemetrySubscription?.cancel() ?? Future<void>.value(),
      _authLinkSubscription?.cancel() ?? Future<void>.value(),
      _devicePresenceSubscription?.cancel() ?? Future<void>.value(),
      _rustPresenceSubscription?.cancel() ?? Future<void>.value(),
    ]);
    _telemetryFlushTimer?.cancel();
    _supabaseRefreshTimer?.cancel();
    _deviceHeartbeatTimer?.cancel();
    _telemetryRealtimeClient.close();
    _cancelPendingPauseResume();
    _phraseQualityTimer?.cancel();
    await _oresTelemetryBridge.close();
    await _persistPendingTelemetry();
    await _voiceCommands.dispose();

    // 2. Synchronous client/scheduler closes — fire them off together.
    _scheduler.dispose();
    _s3StorageClient.close();
    _icloudSyncService.close();
    _backendClient.close();
    _authClient.close();
    _supabaseRestClient.close();
    _deviceRegistry.close();
    _accountGroupService.close();
    _entitlements.close();
    unawaited(_billing.dispose());
    _onboardingComplete.dispose();
    _speechToTextClient.close();
    _memoryPublisher.close();
    _dayOfLifeArchiver.close();
    _musicOAuthService.close();

    // 3. Independent async teardowns + own-stream closes, now that the
    //    subscriptions feeding/reading them are gone. _diagnostics is held back
    //    to step 4 because these may still log to it.
    await Future.wait([
      _contextTriggers.dispose(),
      _collisionSensors.dispose(),
      _devicePresenceClient.dispose(),
      _rustDevicePresenceClient.dispose(),
      _voiceChallengeRecorder.dispose(),
      _uploadRequests.close(),
      _recorder.dispose(),
      _playback.dispose(),
      _feedback.dispose(),
      _config.close(),
      _secrets.close(),
      _segments.close(),
      _isInitializing.close(),
      _isStarting.close(),
      _captureLifecycle.close(),
      _isUploading.close(),
      _transfer.close(),
      _message.close(),
      _detectionsList.close(),
      _consentRequest.close(),
      _voiceRecognition.close(),
      _accountStatus.close(),
      _accountDevices.close(),
      _devicePresence.close(),
      _accountGroup.close(),
      _backgroundCaptureService.dispose(),
    ]);

    // 4. Diagnostics last: the teardowns above may still write to it.
    await _diagnostics.dispose();
  }

  Future<void> _onSegmentClosed(RecordingSegment segment) async {
    final tagged = await _attachGeoTag(segment);
    await _segmentIndex.upsertSegment(tagged);
    // Write the parallel FFT analysis track next to the audio (best-effort, off
    // the realtime capture path). Independent of the loudness-gated detector.
    if (_config.hasValue && _config.value.spectralSidecarEnabled) {
      try {
        await _spectralSidecar.writeForSegment(tagged);
      } catch (error) {
        _diagnostics.add('Spectral sidecar failed: $error');
      }
    }
    final nextSegments = await _segmentIndex.loadSegments();
    _segments.add(nextSegments);
    requestUploadDrain();
    await _maybeArchivePreviousDay();
    await _enforceRetention();
  }

  /// Detects a local calendar-day rollover and, if the "Day of My Life"
  /// SoundCloud archive is enabled, publishes the day that just ended. The
  /// last-seen day is tracked in memory; days missed while the app was fully
  /// closed are not back-filled (a catch-up pass is a follow-up).
  Future<void> _maybeArchivePreviousDay() async {
    if (!_config.hasValue || !_secrets.hasValue) {
      return;
    }
    final today = _localDateOnly(DateTime.now());
    if (!_dayOfLifeArchiver.isEnabled(_config.value, _secrets.value)) {
      _lastSeenLocalDay = today;
      return;
    }
    _lastArchivedDay ??= await _settingsStore.loadLastArchivedDay();

    // One-time startup catch-up: if yesterday was never archived (e.g. the app
    // was closed across midnight), publish it now. Bounded to a single day —
    // multi-day backfill is intentionally out of scope.
    if (!_archiveCaughtUp) {
      _archiveCaughtUp = true;
      final yesterday = _localDateOnly(
        DateTime.now().subtract(const Duration(days: 1)),
      );
      if (_lastArchivedDay == null || yesterday.isAfter(_lastArchivedDay!)) {
        await _archiveDayOfLife(yesterday);
      }
    }

    final last = _lastSeenLocalDay;
    _lastSeenLocalDay = today;
    if (last == null || !today.isAfter(last)) {
      return; // same local day, or first segment since launch
    }
    // The day rolled over; archive the day that just ended (once).
    if (_lastArchivedDay == null || last.isAfter(_lastArchivedDay!)) {
      await _archiveDayOfLife(last);
    }
  }

  /// Assembles [dayLocal]'s local audio + on-device activity notes and publishes
  /// it as a private "Day of My Life" SoundCloud track, pruning the rolling
  /// window. Best-effort; never throws into the capture pipeline.
  Future<void> _archiveDayOfLife(DateTime dayLocal) async {
    try {
      final dayStartUtc = dayLocal.toUtc();
      final dayEndUtc = dayLocal.add(const Duration(days: 1)).toUtc();
      final segments =
          (await _segmentIndex.loadSegments())
              .where(
                (s) =>
                    s.endedAtUtc.isAfter(dayStartUtc) &&
                    s.startedAtUtc.isBefore(dayEndUtc),
              )
              .toList()
            ..sort((a, b) => a.startedAtUtc.compareTo(b.startedAtUtc));
      if (segments.isEmpty) {
        return;
      }
      final wav = await _assembleClipWav(segments);
      final geo = [
        for (final s in segments)
          if (s.geoTag != null) s.geoTag!,
      ];
      final detections = _detectionsList.value
          .where(
            (d) =>
                d.startedAtUtc.isBefore(dayEndUtc) &&
                d.endedAtUtc.isAfter(dayStartUtc),
          )
          .toList();
      final result = await _dayOfLifeArchiver.archiveDay(
        secrets: _secrets.value,
        dayLocal: dayLocal,
        wavBytes: wav,
        detections: detections,
        geo: geo,
        resolvePlaces:
            _config.value.placeNamesEnabled &&
            _config.value.locationTaggingEnabled,
      );
      if (result.didUpload) {
        _lastArchivedDay = dayLocal;
        await _settingsStore.saveLastArchivedDay(dayLocal);
        _message.add(
          'Published "Day of My Life" to SoundCloud '
          '(${result.noteCount} note(s)'
          '${result.prunedCount > 0 ? ', pruned ${result.prunedCount} old day(s)' : ''}).',
        );
        await _feedback.say('Day of my life saved', force: true);
      } else if (result.note != null) {
        _diagnostics.add('Day of My Life: ${result.note}');
      }
    } catch (error) {
      _diagnostics.add('Day of My Life archive failed: $error');
    }
  }

  DateTime _localDateOnly(DateTime dt) {
    final local = dt.toLocal();
    return DateTime(local.year, local.month, local.day);
  }

  /// Stamps a closed segment with the current GPS fix when location tagging is
  /// enabled. Best-effort: a missing fix leaves the segment untagged and never
  /// blocks indexing or upload — evidence is added when available, never required.
  Future<RecordingSegment> _attachGeoTag(RecordingSegment segment) async {
    if (!_config.hasValue ||
        !_config.value.locationTaggingEnabled ||
        segment.geoTag != null) {
      return segment;
    }
    try {
      final tag = await _locationService.currentTag();
      if (tag == null) {
        return segment;
      }
      _diagnostics.add(
        'Tagged segment ${segment.sequence} @ '
        '${tag.latitude.toStringAsFixed(5)}, '
        '${tag.longitude.toStringAsFixed(5)} (${tag.accuracyLabel}).',
      );
      return segment.copyWith(geoTag: tag);
    } catch (error) {
      _diagnostics.add('Location tag skipped: $error');
      return segment;
    }
  }

  Future<void> _drainUploads() async {
    if (_isUploading.value) {
      return;
    }
    if (!_config.hasValue || !_secrets.hasValue) {
      return;
    }
    if (!_config.value.uploadEnabled) {
      return;
    }
    // Power / network gate. Recording (the rolling local window) is untouched;
    // this only defers cloud streaming, so segments stay on device and catch up
    // once the battery recovers or an allowed network is available.
    final gate = await _refreshTransferStatus();
    if (!gate.allowed) {
      _diagnostics.add('Uploads deferred: ${gate.detail ?? 'gated'}');
      return;
    }
    // Refresh identity / registration before reading secrets so the upload runs
    // with a non-expired Supabase token and a device token if one is available.
    await _ensureFreshSupabaseToken();
    await _ensureDeviceRegistered();
    final config = _config.value;
    final secrets = _secrets.value;
    final segments = await _segmentIndex.loadSegments();
    final pending =
        segments
            .where(
              (segment) =>
                  segment.localPath != null &&
                  (segment.uploadStatus == SegmentUploadStatus.pending ||
                      segment.uploadStatus == SegmentUploadStatus.uploading ||
                      segment.uploadStatus == SegmentUploadStatus.failed),
            )
            .toList()
          ..sort((a, b) => a.startedAtUtc.compareTo(b.startedAtUtc));
    final useBackend =
        config.cloudProvider != CloudProvider.s3 &&
        _backendClient.canUseBackend(config, secrets);
    if (!useBackend && config.cloudProvider != CloudProvider.s3) {
      final message =
          '${config.cloudProvider.label} requires the sound recorder backend URL and device token.';
      _diagnostics.add(message);
      if (pending.isNotEmpty) {
        _message.add(message);
      }
      return;
    }
    if (!useBackend && (!config.s3TargetReady || !secrets.hasS3Credentials)) {
      const message =
          'S3 bucket, region, access key, and secret key are required before uploads can run.';
      _diagnostics.add(message);
      if (pending.isNotEmpty) {
        _message.add(message);
      }
      return;
    }
    _isUploading.add(true);
    try {
      for (final segment in pending) {
        final localPath = segment.localPath;
        if (localPath == null) {
          continue;
        }
        var uploading = segment.copyWith(
          uploadStatus: SegmentUploadStatus.uploading,
          error: null,
        );
        await _replaceSegment(uploading);
        late final UploadResult result;
        try {
          if (useBackend) {
            final backendResult = await _uploadViaBackend(
              config: config,
              secrets: secrets,
              segment: uploading,
              file: File(localPath),
            );
            result = backendResult.isSuccess
                ? UploadResult.success(backendResult.remoteKey!)
                : UploadResult.failure(backendResult.error);
          } else {
            result = await _s3StorageClient.uploadSegment(
              config: config,
              secrets: secrets,
              segment: uploading,
              file: File(localPath),
            );
          }
        } catch (error) {
          result = UploadResult.failure('Upload failed: $error');
        }
        final updated = result.isSuccess
            ? uploading.copyWith(
                uploadStatus: SegmentUploadStatus.uploaded,
                remoteKey: result.remoteKey,
                uploadedAtUtc: DateTime.now().toUtc(),
                error: null,
              )
            : uploading.copyWith(
                uploadStatus: SegmentUploadStatus.failed,
                error: result.error,
              );
        await _replaceSegment(updated);
      }
      _message.add(
        pending.isEmpty ? 'No pending uploads.' : 'Upload queue drained.',
      );
      await _flushPendingAlerts();
      await _enforceRetention();
      // Mirror freshly uploaded segments into every linked iCloud destination.
      // iCloud is additive: it can remain linked alongside Drive/Dropbox/S3.
      unawaited(syncIcloudBackups());
    } catch (error) {
      _message.add('Upload queue failed: $error');
    } finally {
      _isUploading.add(false);
    }
  }

  Future<void> _replaceSegment(RecordingSegment segment) async {
    final segments = [..._segments.value];
    final index = segments.indexWhere((item) => item.id == segment.id);
    if (index == -1) {
      segments.add(segment);
    } else {
      segments[index] = segment;
    }
    segments.sort((a, b) => a.startedAtUtc.compareTo(b.startedAtUtc));
    await _segmentIndex.saveSegments(segments);
    _segments.add(segments);
  }

  Future<BackendUploadResult> _uploadViaBackend({
    required AppConfig config,
    required CloudSecrets secrets,
    required RecordingSegment segment,
    required File file,
  }) async {
    var session = _backendSession;
    if (_backendCaptureSessionId != segment.captureSessionId) {
      session = null;
      _backendSession = null;
    }
    if (session == null || !session.isUsable) {
      session = await _backendClient.createUploadSession(
        config: config,
        secrets: secrets,
        captureSessionId: segment.captureSessionId,
      );
      _backendSession = session;
      _backendSessionKey = _sessionKey(config, secrets);
      _backendCaptureSessionId = segment.captureSessionId;
    }
    var result = await _backendClient.uploadSegment(
      config: config,
      secrets: secrets,
      session: session,
      segment: segment,
      file: file,
    );
    if (!result.isSuccess && result.error?.contains('expired') == true) {
      session = await _backendClient.createUploadSession(
        config: config,
        secrets: secrets,
        captureSessionId: segment.captureSessionId,
      );
      _backendSession = session;
      _backendSessionKey = _sessionKey(config, secrets);
      _backendCaptureSessionId = segment.captureSessionId;
      result = await _backendClient.uploadSegment(
        config: config,
        secrets: secrets,
        session: session,
        segment: segment,
        file: file,
      );
    }
    if (result.session != null) {
      _backendSession = result.session;
      _backendSessionKey = _sessionKey(config, secrets);
      _backendCaptureSessionId = segment.captureSessionId;
    }
    return result;
  }

  Future<void> _saveRangeViaS3({
    required AppConfig config,
    required CloudSecrets secrets,
    required List<RecordingSegment> segments,
  }) async {
    var saved = 0;
    var failed = 0;
    for (final segment in segments) {
      final localPath = segment.localPath;
      final result = await _s3StorageClient.saveSegmentPermanently(
        config: config,
        secrets: secrets,
        segment: segment,
        file: localPath == null ? null : File(localPath),
      );
      if (result.isSuccess) {
        saved += 1;
        await _replaceSegment(
          segment.copyWith(
            permanentRemoteKey: result.remoteKey,
            permanentSavedAtUtc: DateTime.now().toUtc(),
            permanentError: null,
          ),
        );
      } else {
        failed += 1;
        await _replaceSegment(segment.copyWith(permanentError: result.error));
      }
    }
    _message.add(_permanentSaveSummary(saved: saved, failed: failed));
  }

  Future<void> _saveRangeViaBackend({
    required AppConfig config,
    required CloudSecrets secrets,
    required DateTime rangeStart,
    required DateTime rangeEnd,
    required List<RecordingSegment> segments,
  }) async {
    final prepared = <RecordingSegment>[];
    var failed = 0;
    for (final segment in segments) {
      var current = segment;
      if (current.remoteKey == null || current.remoteKey!.trim().isEmpty) {
        final localPath = current.localPath;
        if (localPath == null || localPath.trim().isEmpty) {
          failed += 1;
          await _replaceSegment(
            current.copyWith(
              permanentError:
                  'Segment is not available locally or in cloud storage.',
            ),
          );
          continue;
        }
        final uploadResult = await _uploadViaBackend(
          config: config,
          secrets: secrets,
          segment: current,
          file: File(localPath),
        );
        if (!uploadResult.isSuccess) {
          failed += 1;
          await _replaceSegment(
            current.copyWith(
              uploadStatus: SegmentUploadStatus.failed,
              error: uploadResult.error,
              permanentError: uploadResult.error,
            ),
          );
          continue;
        }
        current = current.copyWith(
          uploadStatus: SegmentUploadStatus.uploaded,
          remoteKey: uploadResult.remoteKey,
          uploadedAtUtc: DateTime.now().toUtc(),
          error: null,
        );
        await _replaceSegment(current);
      }
      prepared.add(current);
    }
    if (prepared.isEmpty) {
      _message.add(_permanentSaveSummary(saved: 0, failed: failed));
      return;
    }
    final result = await _backendClient.saveSegmentsPermanently(
      config: config,
      secrets: secrets,
      rangeStartedAtUtc: rangeStart,
      rangeEndedAtUtc: rangeEnd,
      segments: prepared,
    );
    if (!result.isSuccess) {
      for (final segment in prepared) {
        await _replaceSegment(segment.copyWith(permanentError: result.error));
      }
      _message.add(
        _permanentSaveSummary(saved: 0, failed: failed + prepared.length),
      );
      return;
    }
    var saved = 0;
    for (final segment in prepared) {
      final permanentKey = result.remoteKeysBySegmentId[segment.id];
      if (permanentKey == null || permanentKey.trim().isEmpty) {
        failed += 1;
        await _replaceSegment(
          segment.copyWith(
            permanentError: 'Permanent save did not return a storage key.',
          ),
        );
        continue;
      }
      saved += 1;
      await _replaceSegment(
        segment.copyWith(
          permanentRemoteKey: permanentKey,
          permanentSavedAtUtc: DateTime.now().toUtc(),
          permanentError: null,
        ),
      );
    }
    _message.add(_permanentSaveSummary(saved: saved, failed: failed));
  }

  /// Handles one acoustic detection from the FFT engine: optionally enriches it
  /// (ShazamKit song id, cloud STT keyword scan), surfaces it in the UI, and
  /// stores it to Supabase. Errors are logged, never thrown to the stream.
  Future<void> _onDetection(AcousticDetection detection) async {
    if (!_config.hasValue) {
      return;
    }
    // Self-contained: this runs fire-and-forget off a broadcast stream, so it
    // must never let an error escape (it would become an unhandled async error).
    try {
      final config = _config.value;
      var enriched = detection;

      // Music → ShazamKit (iOS only, opt-in).
      if (detection.kind == AcousticDetectionKind.music &&
          config.shazamEnabled &&
          _shazamClient.isSupported &&
          !_musicRecognitionInFlight &&
          (_lastMusicRecognitionAttemptUtc == null ||
              DateTime.now().toUtc().difference(
                    _lastMusicRecognitionAttemptUtc!,
                  ) >=
                  _musicRecognitionCooldown)) {
        final clip = _recorder.recentAudio(window: const Duration(seconds: 5));
        if (clip != null) {
          _musicRecognitionInFlight = true;
          _lastMusicRecognitionAttemptUtc = DateTime.now().toUtc();
          try {
            final match = await _shazamClient.identify(
              pcm16: clip.bytes,
              sampleRate: clip.sampleRate,
              channels: clip.channels,
            );
            if (match != null) {
              enriched = detection.copyWith(
                details: {...detection.details, ...match.toDetails()},
              );
            }
          } catch (error) {
            _diagnostics.add('Shazam match failed: $error');
          } finally {
            _musicRecognitionInFlight = false;
          }
        }
      }

      // Speech → keyword scan. Transcription runs on-device by default (audio
      // stays in the local plaintext window); cloud STT is only an explicit
      // opt-in.
      if (detection.kind == AcousticDetectionKind.speech) {
        // Clear human speech keeps the next segments at full fidelity. If no
        // more speech arrives, adaptive storage naturally returns to its quiet
        // profile after this short hold.
        _recorder.forceHighQualityFor(const Duration(minutes: 2));
        if ((config.voiceIdEnabled ||
                config.voiceCommandsEnabled ||
                config.keywords.isNotEmpty ||
                config.safeWords.isNotEmpty) &&
            !_speechScanInFlight) {
          // Keyword/voice recognition is a sidecar. Never make the detection
          // path (let alone capture) wait on a native model or cloud request.
          unawaited(_runSpeechScan(config, detection));
        }
      }

      if (_isSleepCycleDetection(enriched)) {
        enriched = await _enrichSleepDetection(config, enriched);
      }
      if (enriched.kind == AcousticDetectionKind.sleepCycleAlarm &&
          config.sleepCycleAlarmsEnabled) {
        try {
          await _localNotifications.showSleepCycleAlarm(enriched);
        } catch (error) {
          _diagnostics.add('Sleep-cycle notification failed: $error');
        }
      }

      _appendDetection(enriched);
      await _storeDetections([enriched]);
      if (_isSleepCycleDetection(enriched)) {
        try {
          await _recordSleepCycleObservation(enriched);
        } catch (error) {
          _diagnostics.add('Sleep-cycle profile update failed: $error');
        }
      }
    } catch (error) {
      _diagnostics.add('Acoustic detection handling failed: $error');
    }
  }

  bool _isSleepCycleDetection(AcousticDetection detection) {
    return detection.kind == AcousticDetectionKind.sleepCycle ||
        detection.kind == AcousticDetectionKind.sleepCycleAlarm;
  }

  Future<AcousticDetection> _enrichSleepDetection(
    AppConfig config,
    AcousticDetection detection,
  ) async {
    final details = {...detection.details};
    SleepSensorSnapshot? sensor;
    if (config.sleepMotionSensorConsent || config.sleepAmbientLightConsent) {
      try {
        sensor = await _sleepSensorService.sample(
          motionConsent: config.sleepMotionSensorConsent,
          ambientLightConsent: config.sleepAmbientLightConsent,
        );
      } catch (error) {
        _diagnostics.add('Sleep sensor sample failed: $error');
      }
    }
    final signalValues = sensor?.toSignalValues();
    final transfer = _transfer.valueOrNull;
    final bedtimeScore = config.sleepPhoneContextConsent
        ? _usualBedtimeScore(detection.endedAtUtc.toLocal())
        : null;
    final estimate = _sleepProbabilityModel.estimate(
      sample: SleepSignalSample(
        acousticSleepScore: _detailDouble(details['sleepScore']),
        acousticArousalScore: _detailDouble(details['arousalScore']),
        motionStillnessScore: signalValues?.motionStillnessScore,
        ambientLux: signalValues?.ambientLux,
        isCharging: config.sleepPhoneContextConsent
            ? transfer?.isCharging
            : null,
        usualBedtimeScore: bedtimeScore,
      ),
      consent: SleepSignalConsent(
        audio: true,
        motion: config.sleepMotionSensorConsent,
        ambientLight: config.sleepAmbientLightConsent,
        phoneContext: config.sleepPhoneContextConsent,
      ),
    );
    if (sensor != null) {
      if (sensor.motionAvailable && sensor.motionStillnessScore != null) {
        details['motionStillnessScore'] = _round2(sensor.motionStillnessScore!);
      }
      if (sensor.ambientLightAvailable && sensor.ambientLux != null) {
        details['ambientLux'] = _round2(sensor.ambientLux!);
      }
      if (sensor.screenBrightness != null) {
        details['screenBrightness'] = _round2(sensor.screenBrightness!);
      }
    }
    if (config.sleepPhoneContextConsent) {
      details['phoneCharging'] = transfer?.isCharging;
      if (bedtimeScore != null) {
        details['usualBedtimeScore'] = _round2(bedtimeScore);
      }
    }
    details['sleepProbability'] = _round2(estimate.sleepProbability);
    details['wakeProbability'] = _round2(estimate.wakeProbability);
    details['probabilitySignals'] = estimate.activeSignals;
    return detection.copyWith(details: details);
  }

  double? _detailDouble(Object? value) {
    if (value is double) {
      return value;
    }
    if (value is num) {
      return value.toDouble();
    }
    return double.tryParse(value?.toString() ?? '');
  }

  double _usualBedtimeScore(DateTime local) {
    final hour = local.hour + local.minute / 60.0;
    if (hour >= 22 || hour < 6) {
      return 1.0;
    }
    if (hour >= 20 && hour < 22) {
      return (hour - 20) / 2.0;
    }
    if (hour >= 6 && hour < 8) {
      return 1.0 - (hour - 6) / 2.0;
    }
    return 0.0;
  }

  double _round2(double value) => double.parse(value.toStringAsFixed(2));

  Future<void> _recordSleepCycleObservation(AcousticDetection detection) async {
    final observation = SleepCycleObservation.fromDetection(detection);
    if (observation == null) {
      return;
    }
    _sleepCycleProfile = _sleepCycleProfile.addObservation(observation);
    await _settingsStore.saveSleepCycleProfile(_sleepCycleProfile);
    final current = _config.valueOrNull;
    if (current == null) {
      return;
    }
    final maxCycles = current.sleepCycleMinutesByIndex.length < 6
        ? 6
        : current.sleepCycleMinutesByIndex.length;
    final seeds = _sleepCycleProfile.cycleMinuteSeeds(maxCycles: maxCycles);
    _config.add(current.copyWith(sleepCycleMinutesByIndex: seeds));
  }

  Future<void> _scanSpeechForKeywords(
    AppConfig config,
    AcousticDetection speech,
  ) async {
    final clip = _recorder.recentAudio(window: const Duration(seconds: 6));
    if (clip == null) {
      return;
    }
    try {
      // Speaker matching does not need a transcript and therefore stays fully
      // local even when no on-device speech model is installed. Publish only a
      // short-lived label/color snapshot for the HUD; never log fingerprints.
      VoiceMatch? speakerMatch;
      if (config.voiceIdEnabled) {
        speakerMatch = await voiceProfiles.match(
          mono: pcm16BytesToMonoDoubles(clip.bytes, clip.channels),
          sampleRate: clip.sampleRate,
        );
        _voiceRecognition.add(
          speakerMatch != null && speakerMatch.isMatch
              ? VoiceRecognitionSnapshot(
                  label: speakerMatch.label ?? 'Enrolled voice',
                  colorValue: speakerMatch.colorValue,
                  similarity: speakerMatch.similarity,
                  observedAtUtc: DateTime.now().toUtc(),
                  isKnown: true,
                )
              : VoiceRecognitionSnapshot.unknown(
                  similarity: speakerMatch?.similarity,
                  observedAtUtc: DateTime.now().toUtc(),
                ),
        );
      }

      if (!config.voiceCommandsEnabled &&
          config.keywords.isEmpty &&
          config.safeWords.isEmpty) {
        return;
      }
      String? transcript;
      // 1) On-device transcription — the default. Audio never leaves the phone.
      if (await _onDeviceSpeechClient.isAvailable()) {
        transcript = await _onDeviceSpeechClient.transcribe(
          pcm16: clip.bytes,
          sampleRate: clip.sampleRate,
          channels: clip.channels,
        );
      }
      // 2) Cloud STT — explicit opt-in only; this is the one path that sends
      // audio off-device, and it runs solely when the user has enabled it.
      if (transcript == null && _speechToTextClient.canTranscribe(config)) {
        transcript = await _speechToTextClient.transcribe(
          config: config,
          secrets: _secrets.valueOrNull ?? const CloudSecrets(),
          pcm16: clip.bytes,
          sampleRate: clip.sampleRate,
          channels: clip.channels,
        );
      }
      if (transcript == null) {
        return;
      }
      await _maybeHandleVoiceCommand(config, transcript, speakerMatch);
      final match = _speechToTextClient.matchKeyword(config, transcript);
      if (match == null) {
        return;
      }
      // A heard keyword/safe word dings and lifts recording quality for a
      // sustained window, so the stretch after the phrase stays full fidelity.
      await _feedback.chime();
      _recorder.boostQualityForKeyword(
        Duration(minutes: config.keywordQualityBoostMinutes),
      );
      final keywordEvent = AcousticDetection(
        kind: AcousticDetectionKind.keyword,
        startedAtUtc: speech.startedAtUtc,
        endedAtUtc: speech.endedAtUtc,
        confidence: 1.0,
        captureSessionId: speech.captureSessionId,
        details: {
          'keyword': match.keyword,
          'phraseType': match.isSafeWord ? 'safeWord' : 'keyword',
          'transcript': match.transcript,
          'safeWord': match.isSafeWord,
          if (speakerMatch != null) 'knownVoice': speakerMatch.isMatch,
        },
      );
      _appendDetection(keywordEvent);
      await _storeDetections([keywordEvent]);
      await _activatePhraseQualityBoost(match: match);
      // Reuse the existing magic-phrase alert/email path.
      await _sendAlertForEvent(
        AudioTriggerEvent(
          type: AudioTriggerType.magicPhrase,
          occurredAtUtc: speech.startedAtUtc,
          captureSessionId: speech.captureSessionId,
          sampleIndex: 0,
          phrase: match.keyword,
        ),
      );
    } catch (error) {
      _diagnostics.add('Speech-to-text scan failed: $error');
    }
  }

  Future<void> _runSpeechScan(
    AppConfig config,
    AcousticDetection detection,
  ) async {
    if (_speechScanInFlight) return;
    _speechScanInFlight = true;
    try {
      await _scanSpeechForKeywords(
        config,
        detection,
      ).timeout(const Duration(seconds: 20));
    } on TimeoutException {
      _diagnostics.add('Speech-to-text scan timed out.');
    } finally {
      _speechScanInFlight = false;
    }
  }

  /// Routes a transcript into the voice-command pipeline when enabled.
  ///
  /// Guards, in order: the feature flag; a leading wake word ("hey sonus, …")
  /// unless the dispatcher is mid-dialogue awaiting a follow-up answer; and —
  /// when "Knows your voice" is on with enrolled samples — the speaker must
  /// match an enrolled fingerprint, so a stranger saying "hey sonus, stop
  /// recording" is ignored. An inconclusive match (too little speech in the
  /// window) is allowed through: voice ID is a convenience gate, not
  /// authentication.
  Future<void> _maybeHandleVoiceCommand(
    AppConfig config,
    String transcript,
    VoiceMatch? speakerMatch,
  ) async {
    if (!config.voiceCommandsEnabled) {
      return;
    }
    final normalized = transcript.trim().toLowerCase();
    final hasWakeWord = VoiceCommandParser.wakeWords.any(normalized.startsWith);
    if (!hasWakeWord && !_voiceCommands.hasPendingFollowUp) {
      return;
    }
    if (speakerMatch != null && !speakerMatch.isMatch) {
      _diagnostics.add(
        'Voice command ignored: speaker similarity '
        '${speakerMatch.similarity.toStringAsFixed(2)} is below the enrolled '
        'voice threshold.',
      );
      return;
    }
    final result = await _voiceCommands.dispatch(transcript);
    _diagnostics.add(
      'Voice command ${result.command.intent.name}: '
      '${result.handled ? (result.success ? 'ok' : 'failed') : 'unavailable'}.',
    );
    if (result.spokenResponse.isNotEmpty) {
      _message.add(result.spokenResponse);
    }
  }

  /// Enrolls the last few seconds of live audio as a "Knows your voice"
  /// sample. Returns a user-facing status/error message.
  Future<String> enrollVoiceSample({String? label, int? colorValue}) async {
    final clip = _recorder.recentAudio(window: const Duration(seconds: 5));
    if (clip == null) {
      return 'Start recording, speak normally for a few seconds, then add '
          'the sample.';
    }
    final result = await voiceProfiles.enroll(
      mono: pcm16BytesToMonoDoubles(clip.bytes, clip.channels),
      sampleRate: clip.sampleRate,
      label: label,
      colorValue: colorValue,
    );
    if (result.error != null) {
      return result.error!;
    }
    return 'Voice sample added '
        '(${voiceProfiles.samples.length}/${VoiceProfileService.maxSamples}).';
  }

  Future<void> removeVoiceSample(String id) => voiceProfiles.removeSample(id);

  Future<void> renameVoiceSample(String id, String label) =>
      voiceProfiles.renameSample(id, label);

  Future<void> updateVoiceSampleColor(String id, int colorValue) =>
      voiceProfiles.updateColor(id, colorValue);

  ValueListenable<VoiceUnlockSnapshot> get voiceUnlockState =>
      voiceUnlock.state;

  Future<String> enrollVoiceUnlock({
    required String passphrase,
    required String voiceLabel,
  }) async {
    final secrets = _secrets.valueOrNull;
    if (secrets == null ||
        !supabaseJwtIsPasswordlessAal2(secrets.supabaseAccessToken)) {
      const error =
          'Complete email sign-in and verified two-factor authentication before enrolling voice unlock.';
      _message.add(error);
      return error;
    }
    if (voiceUnlock.state.value.enabled) {
      const error =
          'Voice unlock is already enrolled. Disable it before enrolling a replacement.';
      _message.add(error);
      return error;
    }
    _message.add(
      'Listening for 8 seconds. Say only the private passphrase you entered.',
    );
    try {
      final clip = await _captureVoiceChallengeClip();
      final result = await voiceUnlock.enroll(
        passphrase: passphrase,
        pcm16: clip.bytes,
        sampleRate: clip.sampleRate,
        channels: clip.channels,
        voiceLabel: voiceLabel,
      );
      _message.add(result);
      return result;
    } catch (error) {
      final message = 'Voice-unlock enrollment failed: $error';
      _message.add(message);
      return message;
    }
  }

  Future<String> verifyVoiceUnlock() async {
    _message.add(
      'Listening for 8 seconds. Say your private passphrase, then the three displayed challenge words.',
    );
    try {
      final clip = await _captureVoiceChallengeClip();
      final result = await voiceUnlock.verify(
        pcm16: clip.bytes,
        sampleRate: clip.sampleRate,
        channels: clip.channels,
      );
      _message.add(result);
      return result;
    } catch (error) {
      final message = 'Voice unlock failed: $error';
      _message.add(message);
      return message;
    }
  }

  Future<VoiceChallengeClip> _captureVoiceChallengeClip() async {
    const duration = Duration(seconds: 8);
    if (_recorder.isRecording) {
      await Future<void>.delayed(duration);
      final recent = _recorder.recentAudio(window: duration);
      if (recent == null || recent.bytes.isEmpty) {
        throw StateError(
          'The rolling recorder did not provide a recent voice clip.',
        );
      }
      return VoiceChallengeClip(
        bytes: recent.bytes,
        sampleRate: recent.sampleRate,
        channels: recent.channels,
      );
    }
    return _voiceChallengeRecorder.capture(duration: duration);
  }

  Future<String> disableVoiceUnlock() async {
    final secrets = _secrets.valueOrNull;
    if (secrets == null ||
        !supabaseJwtIsPasswordlessAal2(secrets.supabaseAccessToken)) {
      const error =
          'A verified AAL2 account session is required to disable voice unlock.';
      _message.add(error);
      return error;
    }
    await voiceUnlock.disable();
    const message = 'Voice unlock is disabled.';
    _message.add(message);
    return message;
  }

  Future<void> recoverVoiceUnlockWithAccount() async {
    await voiceUnlock.beginAccountRecovery();
    await signOutSupabase();
    _message.add(
      'Sign in again with an email code and verified second factor to reset voice unlock.',
    );
  }

  void _appendDetection(AcousticDetection detection) {
    if (_detectionsList.isClosed) {
      return;
    }
    final next = [detection, ..._detectionsList.value];
    if (next.length > _maxDetectionsKept) {
      next.removeRange(_maxDetectionsKept, next.length);
    }
    _detectionsList.add(next);
  }

  /// Detail keys never written to the cloud — raw recognized speech is sensitive
  /// and stays on-device (used only for the local alert), so it is stripped
  /// before any row leaves the device.
  static const Set<String> _redactedDetailKeys = {'transcript'};

  /// Persists detections to Supabase under the signed-in user (RLS-scoped).
  /// No-ops silently when Supabase is unconfigured or there is no session.
  /// Sensitive detail fields are redacted before upload.
  Future<void> _storeDetections(List<AcousticDetection> detections) async {
    if (detections.isEmpty || !_config.hasValue || !_secrets.hasValue) {
      return;
    }
    if (!_supabaseRestClient.canInsert(_config.value, _secrets.value)) {
      return;
    }
    final redacted = detections.map((d) {
      if (d.details.keys.any(_redactedDetailKeys.contains)) {
        final clean = {...d.details}
          ..removeWhere((k, _) => _redactedDetailKeys.contains(k));
        return d.copyWith(details: clean);
      }
      return d;
    }).toList();
    await _ensureFreshSupabaseToken();
    final error = await _supabaseRestClient.insertDetections(
      config: _config.value,
      secrets: _secrets.value,
      detections: redacted,
    );
    if (error != null) {
      _diagnostics.add('Acoustic event store: $error');
    }
  }

  Future<void> _sendAlertForEvent(
    AudioTriggerEvent event, {
    bool userVisible = false,
  }) async {
    if (!_config.hasValue || !_secrets.hasValue) {
      return;
    }
    await _ensureFreshSupabaseToken();
    final config = _config.value;
    final secrets = _secrets.value;
    if (!_backendClient.canUseBackend(config, secrets)) {
      if (userVisible) {
        _message.add(
          'Backend URL and device token are required before alert emails can be sent.',
        );
      }
      return;
    }
    final segments = _alertReadySegments(event);
    if (segments.isEmpty) {
      await _queueAlert(event);
      requestUploadDrain();
      if (userVisible) {
        _message.add('Alert queued until matching audio is uploaded.');
      }
      return;
    }
    final segment = segments.isEmpty ? null : segments.last;
    final error = await _backendClient.postAlert(
      config: config,
      secrets: secrets,
      trigger: event.serverTrigger,
      occurredAtUtc: event.occurredAtUtc,
      segmentId: segment?.id,
      sequence: segment?.sequence,
      metadata: event.metadata,
    );
    if (error != null) {
      if (userVisible || event.type != AudioTriggerType.commotion) {
        _message.add(error);
      }
      return;
    }
    _pendingAlertEvents.remove(event);
    await _persistPendingAlerts();
    if (userVisible) {
      _message.add('Alert email requested.');
    }
  }

  List<RecordingSegment> _alertReadySegments(AudioTriggerEvent event) {
    final listenFrom = event.occurredAtUtc.subtract(
      const Duration(seconds: 20),
    );
    final listenTo = event.occurredAtUtc.add(const Duration(seconds: 90));
    final segments =
        _segments.value
            .where(
              (segment) =>
                  segment.uploadStatus == SegmentUploadStatus.uploaded &&
                  segment.remoteKey != null &&
                  segment.endedAtUtc.isAfter(listenFrom) &&
                  segment.startedAtUtc.isBefore(listenTo),
            )
            .toList()
          ..sort((a, b) => a.startedAtUtc.compareTo(b.startedAtUtc));
    return segments;
  }

  Future<void> _queueAlert(AudioTriggerEvent event) async {
    final alreadyQueued = _pendingAlertEvents.any(
      (queued) =>
          queued.type == event.type &&
          queued.occurredAtUtc == event.occurredAtUtc &&
          queued.sampleIndex == event.sampleIndex,
    );
    if (!alreadyQueued) {
      _pendingAlertEvents.add(event);
    }
    if (_pendingAlertEvents.length > 20) {
      _pendingAlertEvents.removeRange(0, _pendingAlertEvents.length - 20);
    }
    await _persistPendingAlerts();
  }

  Future<void> _persistPendingAlerts() async {
    await _settingsStore.savePendingAlerts(_pendingAlertEvents);
  }

  Future<void> _flushPendingAlerts() async {
    if (_pendingAlertEvents.isEmpty) {
      return;
    }
    final pending = [..._pendingAlertEvents];
    for (final event in pending) {
      if (_alertReadySegments(event).isNotEmpty) {
        await _sendAlertForEvent(event);
      }
    }
  }

  String? _sessionKey(AppConfig? config, CloudSecrets? secrets) {
    if (config == null || secrets == null) {
      return null;
    }
    if (!_backendClient.canUseBackend(config, secrets)) {
      return null;
    }
    return '${config.backendBaseUrl.trim()}|${secrets.backendDeviceToken.trim()}';
  }

  String _permanentSaveSummary({required int saved, required int failed}) {
    if (saved > 0) {
      unawaited(_feedback.say('Saved'));
    }
    if (saved > 0 && failed == 0) {
      return 'Permanently saved $saved segment${saved == 1 ? '' : 's'}.';
    }
    if (saved > 0) {
      return 'Permanently saved $saved segment${saved == 1 ? '' : 's'}; $failed failed.';
    }
    return 'Permanent save failed for $failed segment${failed == 1 ? '' : 's'}.';
  }

  Future<void> _enforceRetention() async {
    if (!_config.hasValue || !_secrets.hasValue) {
      return;
    }
    final config = _config.value;
    final now = DateTime.now().toUtc();
    var segments = await _segmentIndex.enforceDeviceRetention(
      segments: await _segmentIndex.loadSegments(),
      cutoffUtc: now.subtract(Duration(hours: config.deviceRetentionHours)),
    );
    // "Space permitting": within the retention window, still yield local disk
    // back to the OS before the device runs out, oldest uploaded/saved first.
    segments = await _segmentIndex.enforceFreeSpaceFloor(
      segments: segments,
      minFreeBytes: minFreeDiskBytes,
      freeBytes: deviceStorageInfo.freeBytes,
    );
    if (!_backendClient.canUseBackend(config, _secrets.value) &&
        config.cloudProvider == CloudProvider.s3 &&
        config.s3TargetReady &&
        _secrets.value.hasS3Credentials) {
      final cutoffUtc = now.subtract(
        Duration(hours: config.cloudRetentionHours),
      );
      final next = <RecordingSegment>[];
      for (final segment in segments) {
        if (segment.remoteKey != null &&
            segment.endedAtUtc.isBefore(cutoffUtc)) {
          final error = await _s3StorageClient.deleteSegmentObjects(
            config: config,
            secrets: _secrets.value,
            audioKey: segment.remoteKey!,
          );
          if (error == null) {
            next.add(
              segment.copyWith(
                remoteKey: null,
                uploadedAtUtc: null,
                uploadStatus: SegmentUploadStatus.localOnly,
              ),
            );
          } else {
            next.add(segment.copyWith(error: error));
          }
        } else {
          next.add(segment);
        }
      }
      segments = await _segmentIndex.dropCloudExpiredRecords(
        segments: next,
        cutoffUtc: cutoffUtc,
      );
    }
    _segments.add(segments);
  }
}
