import 'rust_device_presence_client.dart';
import 'supabase_device_presence_client.dart';

bool sameDevicePresence(DevicePresenceSnapshot a, DevicePresenceSnapshot b) =>
    a.connected == b.connected &&
    a.onlineDeviceIds.length == b.onlineDeviceIds.length &&
    a.onlineDeviceIds.containsAll(b.onlineDeviceIds);

/// Combine independent presence channels into one snapshot. Explicit in/out —
/// callers do not keep a last-supabase / last-rust cache.
DevicePresenceSnapshot combinePresenceSnapshots({
  required DevicePresenceSnapshot supabase,
  required RustPresenceSnapshot rust,
  required DateTime syncedAtUtc,
}) {
  return DevicePresenceSnapshot(
    connected: supabase.connected || rust.connected,
    onlineDeviceIds: Set<String>.unmodifiable({
      ...supabase.onlineDeviceIds,
      ...rust.onlineDeviceIds,
    }),
    syncedAtUtc: syncedAtUtc,
  );
}
