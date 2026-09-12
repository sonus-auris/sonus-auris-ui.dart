/// Shared recorder feature-parity contract with
/// `sonus-auris/sonus-auris-desktop-app.rs`.
///
/// Platform-specific audio, permission, tray, storage, and lifecycle behavior
/// belongs only in [AppPlatformAdapter]. Product logic and acceptance fixtures
/// remain portable across mobile, Flutter desktop, and Rust desktop.
const int crossPlatformParityContractVersion = 1;
const String rustDesktopCounterpart =
    'sonus-auris/sonus-auris-desktop-app.rs';

enum AppSurface { mobile, flutterDesktop, rustDesktop }
enum AppCapability {
  authentication,
  microphoneCapture,
  deviceHotplug,
  rollingWindowRetention,
  playback,
  secureStorage,
  encryptedBackup,
  backgroundRecording,
  launchAtLogin,
  trayAndQuitSemantics,
  notifications,
  consentAndPrivacy,
  telemetry,
  accessibility,
  declarativePagelets,
  applicationUpdates,
}
const Set<AppCapability> requiredParityCapabilities = <AppCapability>{
  AppCapability.authentication,
  AppCapability.microphoneCapture,
  AppCapability.deviceHotplug,
  AppCapability.rollingWindowRetention,
  AppCapability.playback,
  AppCapability.secureStorage,
  AppCapability.encryptedBackup,
  AppCapability.backgroundRecording,
  AppCapability.notifications,
  AppCapability.consentAndPrivacy,
  AppCapability.telemetry,
  AppCapability.accessibility,
  AppCapability.declarativePagelets,
  AppCapability.applicationUpdates,
};
abstract class AppPlatformAdapter {
  const AppPlatformAdapter();
  AppSurface get surface;
  bool supports(AppCapability capability);
}
void verifyRequiredParityCapabilities(AppPlatformAdapter adapter) {
  final missing = requiredParityCapabilities
      .where((capability) => !adapter.supports(capability)).toList();
  if (missing.isNotEmpty) {
    throw StateError('Recorder parity gate failed for ${adapter.surface}: $missing');
  }
}
