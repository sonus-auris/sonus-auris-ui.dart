import 'package:audio_dashcam/src/services/presence_snapshots.dart';
import 'package:audio_dashcam/src/services/rust_device_presence_client.dart';
import 'package:audio_dashcam/src/services/supabase_device_presence_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('combines channels without mutable last-value caches', () {
    final now = DateTime.utc(2026, 8, 29);
    final combined = combinePresenceSnapshots(
      supabase: const DevicePresenceSnapshot(
        connected: true,
        onlineDeviceIds: {'supabase-device'},
      ),
      rust: rustPresenceSnapshot(
        connected: false,
        onlineDeviceIds: {'rust-device'},
      ),
      syncedAtUtc: now,
    );

    expect(combined.connected, isTrue);
    expect(combined.onlineDeviceIds, {'supabase-device', 'rust-device'});
    expect(combined.syncedAtUtc, now);
    expect(
      () => combined.onlineDeviceIds.add('mutable'),
      throwsUnsupportedError,
    );
  });

  test(
    'semantic equality ignores timestamps but observes roster and status',
    () {
      const first = DevicePresenceSnapshot(
        connected: true,
        onlineDeviceIds: {'a'},
      );
      final timestampOnly = DevicePresenceSnapshot(
        connected: true,
        onlineDeviceIds: const {'a'},
        syncedAtUtc: DateTime.utc(2026, 8, 29),
      );
      const disconnected = DevicePresenceSnapshot(
        connected: false,
        onlineDeviceIds: {'a'},
      );
      const changedRoster = DevicePresenceSnapshot(
        connected: true,
        onlineDeviceIds: {'a', 'b'},
      );

      expect(sameDevicePresence(first, timestampOnly), isTrue);
      expect(sameDevicePresence(first, disconnected), isFalse);
      expect(sameDevicePresence(first, changedRoster), isFalse);
    },
  );
}
