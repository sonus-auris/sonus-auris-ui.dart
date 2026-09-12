import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _between(String source, String start, String end) {
  final startIndex = source.indexOf(start);
  final endIndex = source.indexOf(end, startIndex + start.length);
  expect(
    startIndex,
    greaterThanOrEqualTo(0),
    reason: 'missing start marker: $start',
  );
  expect(endIndex, greaterThan(startIndex), reason: 'missing end marker: $end');
  return source.substring(startIndex, endIndex);
}

void main() {
  test('saving or editing a schedule never requests microphone permission', () {
    final controller = File(
      'lib/src/app/app_controller.dart',
    ).readAsStringSync();
    final saveConfigBody = _between(
      controller,
      'Future<void> saveConfig(AppConfig config) async',
      'List<double> _normalizedSleepCycleMinutes',
    );

    expect(
      saveConfigBody,
      contains('recordingSchedule: config.recordingSchedule.normalize()'),
      reason: 'Save is the explicit app-level schedule approval boundary.',
    );
    expect(saveConfigBody, isNot(contains('Permission.microphone')));
    expect(saveConfigBody, isNot(contains('requestOnboardingPermissions')));
  });

  test('the OS microphone prompt remains confined to onboarding', () {
    final controller = File(
      'lib/src/app/app_controller.dart',
    ).readAsStringSync();
    final onboardingPermissionBody = _between(
      controller,
      'Future<void> requestOnboardingPermissions(ConsentRecord record) async',
      'Future<void> _maybeSyncConsent() async',
    );

    expect(
      onboardingPermissionBody,
      contains('Permission.microphone.request()'),
    );
    expect(
      onboardingPermissionBody,
      contains('record.granted(ConsentItem.microphone)'),
    );
  });

  test('background schedule callbacks cannot open the microphone', () {
    final platform = File(
      'lib/src/services/recording_schedule_platform.dart',
    ).readAsStringSync();
    final callback = platform.substring(
      platform.indexOf('Future<void> scheduleAlarmFired(int id) async'),
    );

    expect(callback, isNot(contains('startRecording')));
    expect(callback, isNot(contains('FlutterForegroundTask')));
    expect(callback, isNot(contains('Permission.microphone')));
    expect(callback, contains('kSchedulePendingShouldRecordKey'));
  });

  test('scheduler requires approval and foreground state before a start', () {
    final scheduler = File(
      'lib/src/services/recording_scheduler.dart',
    ).readAsStringSync();

    expect(scheduler, contains('!schedule.hasCurrentAuthorization'));
    expect(scheduler, contains('!current.hasCurrentAuthorization'));
    expect(scheduler, contains('next.startsRecording && !_canStartFromTimer()'));
    expect(
      scheduler,
      contains('microphone start deferred to notification tap/resume'),
    );
  });
}
