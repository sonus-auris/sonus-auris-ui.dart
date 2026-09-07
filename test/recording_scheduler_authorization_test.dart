import 'package:audio_dashcam/src/models/recording_schedule.dart';
import 'package:audio_dashcam/src/services/recording_scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeSchedulePlatform implements SchedulePlatform {
  int cancelCalls = 0;
  int registerCalls = 0;
  List<ScheduleTransition> registered = const [];

  @override
  Future<void> cancelAll() async {
    cancelCalls += 1;
    registered = const [];
  }

  @override
  Future<bool?> drainPendingShouldRecord() async => null;

  @override
  Future<void> register(List<ScheduleTransition> transitions) async {
    registerCalls += 1;
    registered = List.unmodifiable(transitions);
  }
}

RecordingSchedule _schedule() => RecordingSchedule(
  enabled: true,
  timeZoneId: 'America/New_York',
  authorizedAtUtc: DateTime.utc(2026, 9, 7, 11),
  days: [
    const DaySchedule(
      windows: [
        RecordingWindow(startMinute: 8 * 60, endMinute: 23 * 60),
      ],
    ),
    ...List.generate(6, (_) => DaySchedule.empty),
  ],
);

void main() {
  test('stale schedule authorization clears OS registrations', () async {
    final platform = _FakeSchedulePlatform();
    final scheduler = RecordingScheduler(
      platform: platform,
      now: () => DateTime(2026, 9, 7, 7),
      canStartFromTimer: () => true,
      observeAppLifecycle: false,
    );
    final stale = _schedule().withDay(
      0,
      const DaySchedule(
        windows: [
          RecordingWindow(startMinute: 9 * 60, endMinute: 23 * 60),
        ],
      ),
    );

    await scheduler.sync(stale);

    expect(stale.hasCurrentAuthorization, isFalse);
    expect(platform.cancelCalls, 1);
    expect(platform.registerCalls, 0);
    expect(platform.registered, isEmpty);
    scheduler.dispose();
  });

  test('saving a changed schedule reauthorizes and registers transitions', () async {
    final platform = _FakeSchedulePlatform();
    final scheduler = RecordingScheduler(
      platform: platform,
      now: () => DateTime(2026, 9, 7, 7),
      canStartFromTimer: () => true,
      observeAppLifecycle: false,
    );
    final approved = _schedule()
        .withDay(
          0,
          const DaySchedule(
            windows: [
              RecordingWindow(startMinute: 9 * 60, endMinute: 23 * 60),
            ],
          ),
        )
        .normalize(authorizedAtUtc: DateTime.utc(2026, 9, 7, 12));

    await scheduler.sync(approved);

    expect(approved.hasCurrentAuthorization, isTrue);
    expect(approved.authorizationRevision, 2);
    expect(platform.cancelCalls, 0);
    expect(platform.registerCalls, 1);
    expect(platform.registered, isNotEmpty);
    scheduler.dispose();
  });

  test('active-window query fails closed when approval is stale', () {
    final scheduler = RecordingScheduler(
      now: () => DateTime(2026, 9, 7, 10),
      observeAppLifecycle: false,
    );
    final approved = _schedule();
    final stale = approved.copyWith(timeZoneId: 'UTC');

    expect(scheduler.isActiveNow(approved), isTrue);
    expect(scheduler.isActiveNow(stale), isFalse);
    scheduler.dispose();
  });
}
