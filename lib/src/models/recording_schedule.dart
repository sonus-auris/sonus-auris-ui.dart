import 'dart:math' as math;

/// Minutes in a day. A window's `endMinute` may equal this (midnight of the next
/// day) to mean "through the end of the day".
const int kMinutesPerDay = 24 * 60;

/// The smallest length a window can have and the grid the editor snaps to.
const int kScheduleSnapMinutes = 15;

/// Version of the explicit scheduled-capture disclosure.
///
/// Bump this whenever the meaning of a schedule changes materially. A stored
/// authorization with an older version will no longer match and the scheduler
/// will remain disarmed until the user saves/approves the schedule again.
const String kRecordingScheduleDisclosureVersion = 'scheduled-capture-v1';

/// Default policy for schedules that follow the device's local wall clock.
///
/// Callers that offer a fixed IANA timezone (for example `America/New_York`)
/// should persist that identifier here and pass wall-clock values in that zone
/// to [RecordingSchedule.isActiveAt] and transition methods.
const String kDeviceLocalScheduleTimeZone = 'device-local';

/// Durable evidence that the user approved one exact schedule definition.
///
/// [scheduleFingerprint] is a deterministic canonical binding, not a
/// cryptographic signature. It prevents stale approval metadata from silently
/// authorizing changed days, windows, enablement, timezone, or disclosure text.
class RecordingScheduleAuthorization {
  const RecordingScheduleAuthorization({
    required this.revision,
    required this.scheduleFingerprint,
    required this.authorizedAtUtc,
    required this.timeZoneId,
    required this.disclosureVersion,
  });

  final int revision;
  final String scheduleFingerprint;
  final DateTime authorizedAtUtc;
  final String timeZoneId;
  final String disclosureVersion;

  bool matches({
    required String scheduleFingerprint,
    required String timeZoneId,
  }) =>
      revision > 0 &&
      this.scheduleFingerprint == scheduleFingerprint &&
      this.timeZoneId == timeZoneId &&
      disclosureVersion == kRecordingScheduleDisclosureVersion;

  Map<String, dynamic> toJson() => {
    'revision': revision,
    'scheduleFingerprint': scheduleFingerprint,
    'authorizedAtUtc': authorizedAtUtc.toUtc().toIso8601String(),
    'timeZoneId': timeZoneId,
    'disclosureVersion': disclosureVersion,
  };

  factory RecordingScheduleAuthorization.fromJson(
    Map<String, dynamic> json,
  ) =>
      RecordingScheduleAuthorization(
        revision: _asInt(json['revision'], 0),
        scheduleFingerprint: json['scheduleFingerprint'] as String? ?? '',
        authorizedAtUtc:
            DateTime.tryParse(json['authorizedAtUtc'] as String? ?? '')
                ?.toUtc() ??
            DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        timeZoneId:
            (json['timeZoneId'] as String?)?.trim().isNotEmpty == true
                ? (json['timeZoneId'] as String).trim()
                : kDeviceLocalScheduleTimeZone,
        disclosureVersion: json['disclosureVersion'] as String? ?? '',
      );
}

/// A single recording window inside one day, expressed in local minutes from
/// midnight. `[startMinute, endMinute)` — start inclusive, end exclusive. Both
/// are clamped to `0..kMinutesPerDay`.
class RecordingWindow {
  const RecordingWindow({required this.startMinute, required this.endMinute});

  final int startMinute;
  final int endMinute;

  int get lengthMinutes => endMinute - startMinute;

  bool get isValid =>
      startMinute >= 0 &&
      endMinute <= kMinutesPerDay &&
      endMinute > startMinute;

  /// Whether [minute] (0..1439) falls inside this window.
  bool contains(int minute) => minute >= startMinute && minute < endMinute;

  RecordingWindow copyWith({int? startMinute, int? endMinute}) =>
      RecordingWindow(
        startMinute: startMinute ?? this.startMinute,
        endMinute: endMinute ?? this.endMinute,
      );

  Map<String, dynamic> toJson() => {'start': startMinute, 'end': endMinute};

  factory RecordingWindow.fromJson(Map<String, dynamic> json) =>
      RecordingWindow(
        startMinute: _asInt(json['start'] ?? json['startMinute'], 0),
        endMinute: _asInt(json['end'] ?? json['endMinute'], 0),
      );

  @override
  bool operator ==(Object other) =>
      other is RecordingWindow &&
      other.startMinute == startMinute &&
      other.endMinute == endMinute;

  @override
  int get hashCode => Object.hash(startMinute, endMinute);

  @override
  String toString() => 'RecordingWindow($startMinute..$endMinute)';
}

/// One day's worth of recording windows. When [allDay] is true the explicit
/// [windows] are ignored and the day is treated as a single 0..1440 window.
class DaySchedule {
  const DaySchedule({this.allDay = false, this.windows = const []});

  final bool allDay;
  final List<RecordingWindow> windows;

  static const DaySchedule empty = DaySchedule();

  /// Sorted, clamped, de-overlapped windows. Windows that overlap *or touch*
  /// (the end of one equals the start of the next) are fused into one — this is
  /// what makes dragging a handle onto its neighbour "reconnect" the two windows
  /// into a single smooth span. Zero/negative-length windows are dropped.
  List<RecordingWindow> normalizedWindows() {
    final cleaned = <RecordingWindow>[];
    for (final w in windows) {
      final start = w.startMinute.clamp(0, kMinutesPerDay);
      final end = w.endMinute.clamp(0, kMinutesPerDay);
      if (end > start) {
        cleaned.add(RecordingWindow(startMinute: start, endMinute: end));
      }
    }
    cleaned.sort((a, b) => a.startMinute.compareTo(b.startMinute));
    final merged = <RecordingWindow>[];
    for (final w in cleaned) {
      if (merged.isNotEmpty && w.startMinute <= merged.last.endMinute) {
        final last = merged.removeLast();
        merged.add(
          RecordingWindow(
            startMinute: last.startMinute,
            endMinute: math.max(last.endMinute, w.endMinute),
          ),
        );
      } else {
        merged.add(w);
      }
    }
    return merged;
  }

  /// Returns a copy with its windows normalized (and all-day collapsing the
  /// explicit list since it's unused while [allDay]).
  DaySchedule normalize() => DaySchedule(
    allDay: allDay,
    windows: allDay ? const [] : normalizedWindows(),
  );

  /// The windows that are actually active for this day: a single full-day window
  /// when [allDay], otherwise the normalized list.
  List<RecordingWindow> effectiveWindows() => allDay
      ? const [RecordingWindow(startMinute: 0, endMinute: kMinutesPerDay)]
      : normalizedWindows();

  bool isActiveAtMinute(int minute) =>
      effectiveWindows().any((w) => w.contains(minute));

  bool get hasAnyWindow => allDay || normalizedWindows().isNotEmpty;

  DaySchedule copyWith({bool? allDay, List<RecordingWindow>? windows}) =>
      DaySchedule(
        allDay: allDay ?? this.allDay,
        windows: windows ?? this.windows,
      );

  Map<String, dynamic> toJson() => {
    'allDay': allDay,
    'windows': normalizedWindows().map((w) => w.toJson()).toList(),
  };

  factory DaySchedule.fromJson(Map<String, dynamic> json) => DaySchedule(
    allDay: json['allDay'] as bool? ?? false,
    windows: (json['windows'] as List? ?? const [])
        .whereType<Map>()
        .map((e) => RecordingWindow.fromJson(e.cast<String, dynamic>()))
        .toList(),
  );

  @override
  bool operator ==(Object other) =>
      other is DaySchedule &&
      other.allDay == allDay &&
      _listEquals(other.normalizedWindows(), normalizedWindows());

  @override
  int get hashCode => Object.hash(allDay, Object.hashAll(normalizedWindows()));

  @override
  String toString() => 'DaySchedule(allDay: $allDay, windows: $windows)';
}

/// A transition the schedule produces at a wall-clock instant: at [at] the
/// recorder should start ([startsRecording] true) or stop (false).
class ScheduleTransition {
  const ScheduleTransition({required this.at, required this.startsRecording});

  final DateTime at;
  final bool startsRecording;

  @override
  String toString() =>
      'ScheduleTransition($at, ${startsRecording ? "start" : "stop"})';
}

/// A weekly recording schedule. [days] always has length 7; index 0 = Monday
/// through index 6 = Sunday, matching `DateTime.weekday` (1..7) minus one.
///
/// Creating a schedule is treated as explicit approval of that exact immutable
/// definition. Editing via [copyWith] or [withDay] carries the old authorization
/// forward, making it stale until [approve] (or the normal save path's
/// [normalize]) is called. The operating-system microphone grant is deliberately
/// separate and is never requested by this model.
class RecordingSchedule {
  RecordingSchedule({
    required this.enabled,
    required List<DaySchedule> days,
    String timeZoneId = kDeviceLocalScheduleTimeZone,
    RecordingScheduleAuthorization? authorization,
    bool authorize = true,
    int initialAuthorizationRevision = 1,
    DateTime? authorizedAtUtc,
  }) : assert(days.length == 7),
       days = List.unmodifiable(days),
       timeZoneId = _normalizedTimeZoneId(timeZoneId),
       authorization =
           authorization ??
           (authorize
               ? RecordingScheduleAuthorization(
                   revision: math.max(1, initialAuthorizationRevision),
                   scheduleFingerprint: _scheduleFingerprint(
                     enabled,
                     days,
                     _normalizedTimeZoneId(timeZoneId),
                   ),
                   authorizedAtUtc:
                       (authorizedAtUtc ?? DateTime.now()).toUtc(),
                   timeZoneId: _normalizedTimeZoneId(timeZoneId),
                   disclosureVersion: kRecordingScheduleDisclosureVersion,
                 )
               : null);

  final bool enabled;
  final List<DaySchedule> days;

  /// `device-local` or a caller-supplied IANA timezone identifier.
  final String timeZoneId;

  /// App-level schedule approval. This is not the OS microphone permission.
  final RecordingScheduleAuthorization? authorization;

  bool get hasAnyWindows => days.any((day) => day.hasAnyWindow);

  String get scheduleFingerprint =>
      _scheduleFingerprint(enabled, days, timeZoneId);

  /// Disabled schedules are harmless; enabled schedules require a binding that
  /// matches the exact definition and current disclosure version.
  bool get hasCurrentAuthorization =>
      !enabled ||
      (authorization?.matches(
            scheduleFingerprint: scheduleFingerprint,
            timeZoneId: timeZoneId,
          ) ??
          false);

  int get authorizationRevision => authorization?.revision ?? 0;

  /// Monday-first day labels aligned with [days].
  static const List<String> dayLabels = [
    'Monday',
    'Tuesday',
    'Wednesday',
    'Thursday',
    'Friday',
    'Saturday',
    'Sunday',
  ];

  static const List<String> dayShortLabels = [
    'Mon',
    'Tue',
    'Wed',
    'Thu',
    'Fri',
    'Sat',
    'Sun',
  ];

  factory RecordingSchedule.defaultSchedule() => RecordingSchedule(
    enabled: false,
    days: List.generate(7, (_) => DaySchedule.empty),
  );

  /// The [days] index for a Dart [DateTime] (weekday 1=Mon..7=Sun).
  static int dayIndexFor(DateTime dateTime) => dateTime.weekday - 1;

  DaySchedule dayFor(DateTime dateTime) => days[dayIndexFor(dateTime)];

  /// Whether recording should be active at the supplied schedule wall clock.
  bool isActiveAt(DateTime at) {
    if (!enabled) {
      return false;
    }
    final minute = at.hour * 60 + at.minute;
    return dayFor(at).isActiveAtMinute(minute);
  }

  /// The next transition strictly after [from] (schedule-local wall clock),
  /// scanning forward up to [horizonDays]. Returns null when disabled or empty.
  /// Correctly handles back-to-back windows across midnight.
  ScheduleTransition? nextTransitionAfter(
    DateTime from, {
    int horizonDays = 8,
  }) {
    if (!enabled) {
      return null;
    }
    final candidates = <DateTime>[];
    for (var dayOffset = 0; dayOffset <= horizonDays; dayOffset++) {
      // Build the day by calendar arithmetic and each edge from wall-clock
      // hour/minute rather than adding a Duration so DST does not drift a
      // configured wall-clock boundary.
      final date = DateTime(from.year, from.month, from.day + dayOffset);
      for (final w in days[dayIndexFor(date)].effectiveWindows()) {
        candidates
          ..add(
            DateTime(
              date.year,
              date.month,
              date.day,
              w.startMinute ~/ 60,
              w.startMinute % 60,
            ),
          )
          ..add(
            DateTime(
              date.year,
              date.month,
              date.day,
              w.endMinute ~/ 60,
              w.endMinute % 60,
            ),
          );
      }
    }
    candidates.sort();
    for (final at in candidates) {
      if (!at.isAfter(from)) {
        continue;
      }
      final before = isActiveAt(at.subtract(const Duration(minutes: 1)));
      final atState = isActiveAt(at);
      if (atState != before) {
        return ScheduleTransition(at: at, startsRecording: atState);
      }
    }
    return null;
  }

  /// All transitions in `(from, from + horizonDays]`, in chronological order.
  List<ScheduleTransition> upcomingTransitions(
    DateTime from, {
    int horizonDays = 8,
  }) {
    final transitions = <ScheduleTransition>[];
    var cursor = from;
    final limit = from.add(Duration(days: horizonDays));
    while (true) {
      final next = nextTransitionAfter(cursor, horizonDays: horizonDays);
      if (next == null || next.at.isAfter(limit)) {
        break;
      }
      transitions.add(next);
      cursor = next.at;
    }
    return transitions;
  }

  /// Return a new immutable definition. A material change intentionally retains
  /// the previous binding, which becomes stale because its fingerprint no longer
  /// matches. Calling code must explicitly [approve] before scheduling capture.
  RecordingSchedule copyWith({
    bool? enabled,
    List<DaySchedule>? days,
    String? timeZoneId,
  }) =>
      RecordingSchedule(
        enabled: enabled ?? this.enabled,
        days: days ?? this.days,
        timeZoneId: timeZoneId ?? this.timeZoneId,
        authorization: authorization,
        authorize: false,
      );

  /// Replaces one day and invalidates approval when the resulting definition
  /// differs from the approved one.
  RecordingSchedule withDay(int index, DaySchedule day) {
    final next = List<DaySchedule>.from(days);
    next[index] = day;
    return copyWith(days: next);
  }

  /// Explicitly approve this exact schedule definition without touching the
  /// operating-system microphone permission.
  RecordingSchedule approve({DateTime? atUtc}) => RecordingSchedule(
    enabled: enabled,
    days: days,
    timeZoneId: timeZoneId,
    authorization: RecordingScheduleAuthorization(
      revision: math.max(1, authorizationRevision + 1),
      scheduleFingerprint: scheduleFingerprint,
      authorizedAtUtc: (atUtc ?? DateTime.now()).toUtc(),
      timeZoneId: timeZoneId,
      disclosureVersion: kRecordingScheduleDisclosureVersion,
    ),
    authorize: false,
  );

  /// Normalize all days before persistence. The settings save action is the
  /// user's approval action, so changed definitions are re-bound exactly once;
  /// unchanged definitions preserve their existing authorization timestamp.
  RecordingSchedule normalize({
    bool approveChanges = true,
    DateTime? authorizedAtUtc,
  }) {
    final normalized = copyWith(
      days: days.map((day) => day.normalize()).toList(growable: false),
    );
    if (!approveChanges || normalized.hasCurrentAuthorization) {
      return normalized;
    }
    return normalized.approve(atUtc: authorizedAtUtc);
  }

  Map<String, dynamic> toJson() => {
    'enabled': enabled,
    'timeZoneId': timeZoneId,
    'days': days.map((day) => day.toJson()).toList(),
    if (authorization != null) 'authorization': authorization!.toJson(),
  };

  factory RecordingSchedule.fromJson(Map<String, dynamic>? json) {
    if (json == null) {
      return RecordingSchedule.defaultSchedule();
    }
    final days = List<DaySchedule>.generate(
      7,
      (_) => DaySchedule.empty,
      growable: false,
    );
    final rawDays = json['days'] as List? ?? const [];
    for (var index = 0; index < rawDays.length && index < 7; index++) {
      final rawDay = rawDays[index];
      if (rawDay is! Map) {
        continue;
      }
      final map = rawDay.cast<String, dynamic>();
      final weekday = _asInt(map['dayOfWeek'], index + 1);
      final dayIndex = (weekday - 1).clamp(0, 6).toInt();
      days[dayIndex] = DaySchedule.fromJson(map);
    }
    final timeZoneId =
        (json['timeZoneId'] as String?)?.trim().isNotEmpty == true
            ? (json['timeZoneId'] as String).trim()
            : kDeviceLocalScheduleTimeZone;
    final rawAuthorization = json['authorization'];
    if (rawAuthorization is Map) {
      return RecordingSchedule(
        enabled: json['enabled'] as bool? ?? false,
        days: days,
        timeZoneId: timeZoneId,
        authorization: RecordingScheduleAuthorization.fromJson(
          rawAuthorization.cast<String, dynamic>(),
        ),
        authorize: false,
      );
    }

    // Backward-compatible migration: an already-persisted schedule represents
    // prior explicit user intent. Bind it once instead of prompting merely
    // because the app was upgraded.
    return RecordingSchedule(
      enabled: json['enabled'] as bool? ?? false,
      days: days,
      timeZoneId: timeZoneId,
      authorize: true,
      initialAuthorizationRevision: 1,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is RecordingSchedule &&
      other.enabled == enabled &&
      other.timeZoneId == timeZoneId &&
      other.hasCurrentAuthorization == hasCurrentAuthorization &&
      _listEquals(other.days, days);

  @override
  int get hashCode => Object.hash(
    enabled,
    timeZoneId,
    hasCurrentAuthorization,
    Object.hashAll(days),
  );

  @override
  String toString() =>
      'RecordingSchedule(enabled: $enabled, timeZoneId: $timeZoneId, '
      'authorized: $hasCurrentAuthorization, days: $days)';
}

String _normalizedTimeZoneId(String value) {
  final trimmed = value.trim();
  return trimmed.isEmpty ? kDeviceLocalScheduleTimeZone : trimmed;
}

String _scheduleFingerprint(
  bool enabled,
  List<DaySchedule> days,
  String timeZoneId,
) {
  final buffer = StringBuffer()
    ..write('v1|')
    ..write(enabled ? '1' : '0')
    ..write('|')
    ..write(_normalizedTimeZoneId(timeZoneId));
  for (final day in days) {
    buffer
      ..write('|')
      ..write(day.allDay ? 'A' : 'W')
      ..write(':');
    if (!day.allDay) {
      for (final window in day.normalizedWindows()) {
        buffer
          ..write(window.startMinute)
          ..write('-')
          ..write(window.endMinute)
          ..write(',');
      }
    }
  }
  return buffer.toString();
}

bool _listEquals<T>(List<T> a, List<T> b) {
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}

int _asInt(Object? value, int fallback) {
  if (value is int) {
    return value;
  }
  if (value is num) {
    return value.round();
  }
  return int.tryParse(value?.toString() ?? '') ?? fallback;
}
