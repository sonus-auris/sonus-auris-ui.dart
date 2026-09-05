import 'package:audio_dashcam/src/app/session_reauthentication_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final startedAt = DateTime.utc(2026, 1, 1);

  test('short-lived JWT session has no reminder before week five', () {
    final decision = evaluateSessionReauthentication(
      sessionStartedAtUtc: startedAt,
      lastReminderCheckpoint: 0,
      now: startedAt.add(const Duration(days: 34)),
    );

    expect(decision.expired, isFalse);
    expect(decision.shouldWarn, isFalse);
  });

  test('warns once at five weeks and again at ten weeks', () {
    final fiveWeeks = evaluateSessionReauthentication(
      sessionStartedAtUtc: startedAt,
      lastReminderCheckpoint: 0,
      now: startedAt.add(const Duration(days: 35)),
    );
    expect(fiveWeeks.shouldWarn, isTrue);
    expect(fiveWeeks.reminderCheckpoint, 1);

    final duplicate = evaluateSessionReauthentication(
      sessionStartedAtUtc: startedAt,
      lastReminderCheckpoint: 1,
      now: startedAt.add(const Duration(days: 50)),
    );
    expect(duplicate.shouldWarn, isFalse);

    final tenWeeks = evaluateSessionReauthentication(
      sessionStartedAtUtc: startedAt,
      lastReminderCheckpoint: 1,
      now: startedAt.add(const Duration(days: 70)),
    );
    expect(tenWeeks.shouldWarn, isTrue);
    expect(tenWeeks.reminderCheckpoint, 2);
  });

  test('requires full sign-in at fifteen weeks', () {
    final decision = evaluateSessionReauthentication(
      sessionStartedAtUtc: startedAt,
      lastReminderCheckpoint: 2,
      now: startedAt.add(const Duration(days: 105)),
    );

    expect(decision.expired, isTrue);
    expect(decision.message, contains('15-week'));
  });

  test('future session clocks fail closed without a false age warning', () {
    final decision = evaluateSessionReauthentication(
      sessionStartedAtUtc: startedAt.add(const Duration(minutes: 2)),
      lastReminderCheckpoint: 0,
      now: startedAt,
    );

    expect(decision.expired, isFalse);
    expect(decision.shouldWarn, isFalse);
  });
}
