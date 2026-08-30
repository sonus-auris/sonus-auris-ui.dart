import 'rust_device_presence_client.dart';
import 'supabase_device_presence_client.dart';

bool sameDevicePresence(
  DevicePresenceSnapshot left,
  DevicePresenceSnapshot right,
) => sameDevicePresenceSnapshot(left, right);

/// Purely combines independent presence channels into one immutable snapshot.
///
/// The RxDart pipeline owns the latest value from each source, so callers do
/// not maintain mutable last-Supabase/last-Rust caches beside the stream.
DevicePresenceSnapshot combinePresenceSnapshots({
  required DevicePresenceSnapshot supabase,
  required RustPresenceSnapshot rust,
  required DateTime syncedAtUtc,
}) => DevicePresenceSnapshot(
  connected: supabase.connected || rust.connected,
  onlineDeviceIds: Set<String>.unmodifiable({
    ...supabase.onlineDeviceIds,
    ...rust.onlineDeviceIds,
  }),
  syncedAtUtc: syncedAtUtc,
);
