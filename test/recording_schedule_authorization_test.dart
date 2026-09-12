import 'package:audio_dashcam/src/models/recording_schedule.dart';
import 'package:flutter_test/flutter_test.dart';

RecordingSchedule _weekdaySchedule({
  int startMinute = 8 * 60,
  int endMinute = 23 * 60,
  String timeZoneId = 'America/New_York',
}) => RecordingSchedule(
  enabled: true,
  timeZoneId: timeZoneId,
  authorizedAtUtc: DateTime.utc(2026, 9, 7, 12),
  days: [
    DaySchedule(
      windows: [
        RecordingWindow(startMinute: startMinute, endMinute: endMinute),
      ],
    ),
    ...List.generate(6, (_) => DaySchedule.empty),
  ],
);

void main() {
  test('new schedule binds approval to its exact definition', () {
    final schedule = _weekdaySchedule();

    expect(schedule.hasCurrentAuthorization, isTrue);
    expect(schedule.authorizationRevision, 1);
    expect(schedule.authorization?.timeZoneId, 'America/New_York');
    expect(
      schedule.authorization?.disclosureVersion,
      kRecordingScheduleDisclosureVersion,
    );
  });

  test('unchanged copies retain the existing approval without re-prompting', () {
    final original = _weekdaySchedule();
    final unchanged = original.copyWith();

    expect(unchanged.hasCurrentAuthorization, isTrue);
    expect(unchanged.authorizationRevision, original.authorizationRevision);
    expect(
      unchanged.authorization?.authorizedAtUtc,
      original.authorization?.authorizedAtUtc,
    );
  });

  test('changing a window invalidates approval until settings are saved', () {
    final original = _weekdaySchedule();
    final changed = original.withDay(
      0,
      const DaySchedule(
        windows: [
          RecordingWindow(startMinute: 9 * 60, endMinute: 23 * 60),
        ],
      ),
    );

    expect(changed.hasCurrentAuthorization, isFalse);

    final saved = changed.normalize(
      authorizedAtUtc: DateTime.utc(2026, 9, 7, 13),
    );
    expect(saved.hasCurrentAuthorization, isTrue);
    expect(saved.authorizationRevision, original.authorizationRevision + 1);
    expect(
      saved.authorization?.authorizedAtUtc,
      DateTime.utc(2026, 9, 7, 13),
    );
  });

  test('changing the timezone policy invalidates approval', () {
    final original = _weekdaySchedule();
    final changed = original.copyWith(timeZoneId: 'UTC');

    expect(changed.hasCurrentAuthorization, isFalse);
    expect(changed.normalize().hasCurrentAuthorization, isTrue);
  });

  test('tampering with persisted windows leaves the schedule disarmed', () {
    final json = _weekdaySchedule().toJson();
    final days = (json['days'] as List).cast<Map<String, dynamic>>();
    days[0] = {
      'allDay': false,
      'windows': [
        {'start': 7 * 60, 'end': 23 * 60},
      ],
    };

    final restored = RecordingSchedule.fromJson(json);

    expect(restored.hasCurrentAuthorization, isFalse);
  });

  test('expired disclosure leaves the schedule disarmed', () {
    final json = _weekdaySchedule().toJson();
    final authorization = Map<String, dynamic>.from(
      json['authorization'] as Map,
    );
    authorization['disclosureVersion'] = 'scheduled-capture-v0';
    json['authorization'] = authorization;

    final restored = RecordingSchedule.fromJson(json);

    expect(restored.hasCurrentAuthorization, isFalse);
  });

  test('legacy persisted schedules migrate once without nagging the user', () {
    final json = _weekdaySchedule().toJson()
      ..remove('authorization')
      ..remove('timeZoneId');

    final restored = RecordingSchedule.fromJson(json);

    expect(restored.timeZoneId, kDeviceLocalScheduleTimeZone);
    expect(restored.hasCurrentAuthorization, isTrue);
    expect(restored.authorizationRevision, 1);
  });

  test('authorization survives an untampered JSON round trip', () {
    final original = _weekdaySchedule();
    final restored = RecordingSchedule.fromJson(original.toJson());

    expect(restored, original);
    expect(restored.scheduleFingerprint, original.scheduleFingerprint);
    expect(
      restored.authorization?.authorizedAtUtc,
      original.authorization?.authorizedAtUtc,
    );
  });
}
