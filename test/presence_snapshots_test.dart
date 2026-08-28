import 'package:audio_dashcam/src/services/presence_snapshots.dart';
import 'package:audio_dashcam/src/services/rust_device_presence_client.dart';
import 'package:audio_dashcam/src/services/supabase_device_presence_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('combines presence channels without a last-value cache', () {
    final now = DateTime.utc(2026, 8, 27);
    final combined = combinePresenceSnapshots(
      supabase: const DevicePresenceSnapshot(
        connected: true,
        onlineDeviceIds: {'a'},
      ),
      rust: rustPresenceSnapshot(connected: false, onlineDeviceIds: {'b'}),
      syncedAtUtc: now,
    );

    expect(combined.connected, isTrue);
    expect(combined.onlineDeviceIds, {'a', 'b'});
    expect(combined.syncedAtUtc, now);
  });

  test('duplicate connection snapshots collapse', () {
    const first = DevicePresenceSnapshot(
      connected: true,
      onlineDeviceIds: {'a'},
    );
    const second = DevicePresenceSnapshot(
      connected: true,
      onlineDeviceIds: {'a'},
    );
    const third = DevicePresenceSnapshot(
      connected: false,
      onlineDeviceIds: {'a'},
    );
    expect(sameDevicePresence(first, second), isTrue);
    expect(sameDevicePresence(first, third), isFalse);
  });
}
