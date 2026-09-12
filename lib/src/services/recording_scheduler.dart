// Timer logic that reconciles capture at schedule-window boundaries, plus the SchedulePlatform seam for OS wake-ups.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../models/recording_schedule.dart';
import 'diagnostic_log.dart';

/// OS-level registration of schedule transitions. Implementations register
/// alarms/reminders so a user can see a window boundary even when the app is not
/// foregrounded. Abstracted so the timer logic can be tested without plugins.
abstract class SchedulePlatform {
  /// Register OS events for [transitions] (already chronological). Replaces any
  /// previously registered events.
  Future<void> register(List<ScheduleTransition> transitions);

  /// Cancel every previously registered OS event.
  Future<void> cancelAll();

  /// Return and clear the last OS barrier command, when a background callback
  /// recorded one for the main isolate to reconcile.
  Future<bool?> drainPendingShouldRecord();
}

/// No-op platform used on desktop and in tests.
class NoopSchedulePlatform implements SchedulePlatform {
  const NoopSchedulePlatform();

  @override
  Future<void> cancelAll() async {}

  @override
  Future<bool?> drainPendingShouldRecord() async => null;

  @override
  Future<void> register(List<ScheduleTransition> transitions) async {}
}

bool _appIsForeground() {
  final state = WidgetsBinding.instance.lifecycleState;
  return state == null || state == AppLifecycleState.resumed;
}

/// Drives start/stop reconciliation from a [RecordingSchedule].
///
/// Three independent gates are enforced:
///  1. The immutable schedule must carry current app-level authorization for its
///     exact windows, timezone policy, and disclosure version.
///  2. An in-app [Timer] reaches the next transition. Stop transitions always
///     reconcile. Start transitions reconcile automatically only while the app
///     is foregrounded; a background start is deferred to a user-visible local
///     notification and subsequent foreground resume.
///  3. OS-level events registered through [SchedulePlatform] persist the desired
///     barrier state and display reminders without starting microphone capture.
///
/// Schedule authorization never requests or substitutes for the operating
/// system's microphone permission.
class RecordingScheduler {
  RecordingScheduler({
    DiagnosticLog? diagnostics,
    SchedulePlatform? platform,
    DateTime Function()? now,
    bool Function()? canStartFromTimer,
    bool observeAppLifecycle = true,
  }) : _diagnostics = diagnostics,
       _platform = platform ?? const NoopSchedulePlatform(),
       _now = now ?? DateTime.now,
       _canStartFromTimer = canStartFromTimer ?? _appIsForeground {
    if (observeAppLifecycle) {
      _lifecycleListener = AppLifecycleListener(
        onResume: reconcileAfterForegroundResume,
      );
    }
  }

  final DiagnosticLog? _diagnostics;
  final SchedulePlatform _platform;
  final DateTime Function() _now;
  final bool Function() _canStartFromTimer;

  /// Called when capture should reconcile against the current schedule:
  /// `true` = should be recording now, `false` = should stop. The controller
  /// preserves manually owned sessions when applying the result.
  void Function(bool shouldRecord)? onTransition;

  Timer? _timer;
  RecordingSchedule? _schedule;
  AppLifecycleListener? _lifecycleListener;
  Future<void> _platformTail = Future<void>.value();
  int _revision = 0;
  bool _disposed = false;

  /// Whether recording should be active right now per the last authorized
  /// schedule. A stale or tampered authorization always returns false.
  bool isActiveNow(RecordingSchedule schedule) =>
      schedule.hasCurrentAuthorization && schedule.isActiveAt(_now());

  /// Re-evaluate [schedule]: (re)register OS events and (re)arm the in-app timer.
  /// Cancels everything when disabled or when approval no longer matches the
  /// exact schedule definition.
  Future<void> sync(RecordingSchedule schedule) async {
    if (_disposed) {
      return;
    }
    final revision = ++_revision;
    _schedule = schedule;
    _timer?.cancel();
    _timer = null;
    if (!schedule.enabled) {
      _diagnostics?.add('Recording schedule disabled; clearing OS events.');
      await _enqueuePlatformMutation(revision, _platform.cancelAll);
      return;
    }
    if (!schedule.hasCurrentAuthorization) {
      _diagnostics?.add(
        'Recording schedule changed or disclosure expired; clearing OS events '
        'until the user saves and approves the current definition.',
      );
      await _enqueuePlatformMutation(revision, _platform.cancelAll);
      return;
    }
    final from = _now();
    final transitions = schedule.upcomingTransitions(from);
    _diagnostics?.add(
      'Recording schedule sync: ${transitions.length} upcoming transition(s), '
      'authorization revision ${schedule.authorizationRevision}.',
    );
    // The precise in-app timer must not wait on plugin readiness. Revision
    // checks below make this safe: a newer sync cancels this timer immediately,
    // while OS mutations are serialized independently.
    _armTimer(schedule, from, revision);
    await _enqueuePlatformMutation(
      revision,
      () => _platform.register(transitions),
    );
  }

  Future<bool?> drainPendingShouldRecord() =>
      _platform.drainPendingShouldRecord();

  /// Reconcile the authoritative wall-clock state when Flutter reports that the
  /// app is visible again. This is the foreground half of the schedule-start
  /// contract: a background timer/alarm can notify, but cannot open the mic.
  void reconcileAfterForegroundResume() {
    if (_disposed) {
      return;
    }
    final schedule = _schedule;
    if (schedule == null ||
        !schedule.enabled ||
        !schedule.hasCurrentAuthorization) {
      return;
    }
    final shouldRecord = schedule.isActiveAt(_now());
    _diagnostics?.add(
      'App resumed; reconciling authorized schedule to '
      '${shouldRecord ? "recording" : "idle"}.',
    );
    onTransition?.call(shouldRecord);
  }

  Future<void> _enqueuePlatformMutation(
    int revision,
    Future<void> Function() mutation,
  ) {
    final previous = _platformTail;
    final next = () async {
      try {
        await previous;
      } catch (_) {
        // Keep the queue usable if an older platform implementation escaped an
        // error despite the catch below.
      }
      if (_disposed || revision != _revision) {
        return;
      }
      try {
        await mutation();
      } catch (error) {
        _diagnostics?.add('Schedule OS synchronization failed: $error');
      }
    }();
    _platformTail = next;
    return next;
  }

  void _armTimer(RecordingSchedule schedule, DateTime from, int revision) {
    // Cancel any timer armed by a concurrent sync() so exactly one is live —
    // otherwise an orphaned timer would fire a duplicate transition.
    _timer?.cancel();
    _timer = null;
    if (_disposed ||
        revision != _revision ||
        !schedule.hasCurrentAuthorization) {
      return;
    }
    final next = schedule.nextTransitionAfter(from);
    if (next == null) {
      return;
    }
    var wait = next.at.difference(from);
    if (wait.isNegative) {
      wait = Duration.zero;
    }
    _timer = Timer(wait, () {
      if (_disposed || revision != _revision) {
        return;
      }
      final current = _schedule;
      if (current == null ||
          !current.enabled ||
          !current.hasCurrentAuthorization) {
        _diagnostics?.add(
          'Schedule transition ignored because authorization is no longer '
          'current.',
        );
        return;
      }
      final action = next.startsRecording ? 'start' : 'stop';
      if (next.startsRecording && !_canStartFromTimer()) {
        _diagnostics?.add(
          'Schedule timer reached a start boundary while the app was not '
          'foregrounded; microphone start deferred to notification tap/resume.',
        );
      } else {
        _diagnostics?.add('Schedule timer fired: $action recording.');
        onTransition?.call(next.startsRecording);
      }
      // Re-arm against the now-current authorized schedule for the following
      // barrier.
      unawaited(sync(current));
    });
  }

  void dispose() {
    _disposed = true;
    _revision += 1;
    _schedule = null;
    _timer?.cancel();
    _timer = null;
    _lifecycleListener?.dispose();
    _lifecycleListener = null;
  }
}
