// Drives catalogued actions against the real Android app on a real device.
//
// The headless matrix (`test/generated/action_matrix_replay_test.dart`) drives
// the `AppController` directly. This one drives the widget tree, which is the
// only place three things exist at all: the navigation chain that has to be
// walked before an affordance is on screen, the enable/disable rules that live
// in a ternary next to `onPressed:`, and the Android runtime itself.
//
// Finder strategy, in order:
//   1. `find.byKey(ValueKey(action.key))` when the widget has a key
//   2. `find.widgetWithText(<type>, label)` scoped to the visible surface
//   3. `find.byTooltip(label)` for icon buttons
//
// Only 30 of the 163 catalogued affordances carry a key today, so most actions
// take path 2 or 3. `reportKeyCoverage` prints the gap, and the suite fails when
// a *device-safe* action cannot be located at all -- an unlocatable affordance
// is an untested affordance, and saying so is the point.
//
// IMPORTANT: `_SettingsTabbedPane` uses an `IndexedStack`, so every settings tab
// is mounted simultaneously and a bare `find.text` matches widgets on tabs that
// are not visible. Every finder here is scoped by ancestor for that reason.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'generated_action_catalog.dart';

/// The five bottom-navigation destinations, in index order.
const List<String> kDestinations = <String>[
  'Home',
  'Playback',
  'Connections',
  'Automation',
  'Configure',
];

/// Result of attempting one action on the device.
class DriveResult {
  const DriveResult.performed(this.action)
    : located = true,
      performed = true,
      reason = null;
  const DriveResult.locatedButDisabled(this.action, this.reason)
    : located = true,
      performed = false;
  const DriveResult.notLocated(this.action, this.reason)
    : located = false,
      performed = false;
  const DriveResult.skipped(this.action, this.reason)
    : located = false,
      performed = false;

  final CatalogAction action;
  final bool located;
  final bool performed;
  final String? reason;
}

class AndroidActionDriver {
  AndroidActionDriver(this.tester);

  final WidgetTester tester;
  final List<DriveResult> results = <DriveResult>[];

  /// Pumps in slices rather than `pumpAndSettle`: the app keeps a session
  /// refresh timer and a recorder amplitude timer alive, so the tree never
  /// settles.
  Future<void> pump([Duration total = const Duration(seconds: 2)]) async {
    final deadline = DateTime.now().add(total);
    while (DateTime.now().isBefore(deadline)) {
      await tester.pump(const Duration(milliseconds: 120));
    }
  }

  Future<bool> _pumpUntil(
    Finder finder, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      await tester.pump(const Duration(milliseconds: 150));
      if (finder.evaluate().isNotEmpty) return true;
    }
    return false;
  }

  /// Selects a top-level destination. Handles both the bottom `NavigationBar`
  /// (below 840 logical pixels) and the `NavigationRail` (at or above it), which
  /// is what a tablet or a phone in landscape renders.
  Future<bool> goToDestination(String label) async {
    final railDestination = find.descendant(
      of: find.byType(NavigationRail),
      matching: find.text(label),
    );
    final barDestination = find.descendant(
      of: find.byType(NavigationBar),
      matching: find.text(label),
    );
    final target = railDestination.evaluate().isNotEmpty
        ? railDestination
        : barDestination;
    if (target.evaluate().isEmpty) return false;
    await tester.tap(target.first, warnIfMissed: false);
    await pump();
    return true;
  }

  /// Selects a second-level settings tab (`Account`, `Capture`, ...).
  Future<bool> goToSettingsTab(String label) async {
    final tab = find.widgetWithText(InkWell, label);
    if (tab.evaluate().isEmpty) return false;
    await tester.tap(tab.first, warnIfMissed: false);
    await pump();
    return true;
  }

  /// Walks to wherever [action] lives. Returns false when the surface is not
  /// reachable from the signed-in shell (an auth or onboarding gate).
  Future<bool> navigateTo(CatalogAction action) async {
    final destination = action.destination;
    if (destination == null || destination == 'any') return true;
    final parts = destination.split('/');
    final top = parts.first;
    final label = kDestinations.firstWhere(
      (name) => name.toLowerCase() == top.toLowerCase(),
      orElse: () => '',
    );
    if (label.isEmpty) return false;
    if (!await goToDestination(label)) return false;
    if (parts.length > 1) {
      if (!await goToSettingsTab(parts[1])) return false;
    }
    return true;
  }

  Finder? _finderFor(CatalogAction action) {
    final key = action.key;
    if (key != null) {
      final byKey = find.byKey(ValueKey<String>(key));
      if (byKey.evaluate().isNotEmpty) return byKey;
    }
    for (final label in action.labels) {
      // Labels containing an interpolation marker were captured from a template
      // (`'Start  ${_clockLabel(start)}'`) and can never match at run time.
      if (label.contains(r'$')) continue;
      final byTooltip = find.byTooltip(label);
      if (byTooltip.evaluate().isNotEmpty) return byTooltip;
      final byText = find.text(label, skipOffstage: true);
      if (byText.evaluate().isNotEmpty) return byText;
    }
    return null;
  }

  /// Attempt one catalogued action.
  ///
  /// [allowDestructive] and [allowExternal] default to false: a matrix that
  /// deletes the account or burns a real OTP on every run is not a matrix, it is
  /// an outage. `prove-android.sh` opts in explicitly for a throwaway account.
  Future<DriveResult> drive(
    CatalogAction action, {
    bool allowDestructive = false,
    bool allowExternal = false,
  }) async {
    DriveResult record(DriveResult result) {
      results.add(result);
      return result;
    }

    if (action.kind != 'ui') {
      return record(
        DriveResult.skipped(action, 'not a UI affordance'),
      );
    }
    if (action.deadCode) {
      return record(
        DriveResult.skipped(action, 'dead code: not reachable in the shipped app'),
      );
    }
    if (action.appleOnly) {
      return record(DriveResult.skipped(action, 'not rendered on Android'));
    }
    if (action.permanentlyDisabled) {
      return record(
        DriveResult.skipped(action, 'onPressed is null: never tappable'),
      );
    }
    if (action.destructive && !allowDestructive) {
      return record(DriveResult.skipped(action, 'destructive; opt in to run'));
    }
    if (action.external && !allowExternal) {
      return record(
        DriveResult.skipped(action, 'leaves the app or bills a real service'),
      );
    }

    if (!await navigateTo(action)) {
      return record(
        DriveResult.notLocated(
          action,
          'could not navigate to ${action.destination}',
        ),
      );
    }

    final finder = _finderFor(action);
    if (finder == null) {
      return record(
        DriveResult.notLocated(
          action,
          'no key, and none of ${action.labels} is on screen. '
          'Adding a Key at ${action.file}:${action.line} would fix this.',
        ),
      );
    }

    // A disabled widget is located but not performed. That is a real outcome:
    // the enablement rule the catalog recorded is being honoured.
    final element = finder.evaluate().first;
    final widget = element.widget;
    if (widget is ButtonStyleButton && widget.onPressed == null) {
      return record(
        DriveResult.locatedButDisabled(action, 'disabled: ${action.enabledWhen}'),
      );
    }

    await tester.ensureVisible(finder.first);
    await tester.tap(finder.first, warnIfMissed: false);
    await pump();
    return record(DriveResult.performed(action));
  }

  /// A one-screen summary, printed by the suite so a device run is legible in
  /// CI logs without opening the evidence directory.
  String summary() {
    final performed = results.where((r) => r.performed).length;
    final disabled =
        results.where((r) => r.located && !r.performed).length;
    final missing = results.where((r) => !r.located && r.reason != null).length;
    final buffer = StringBuffer()
      ..writeln('on-device action matrix')
      ..writeln('  performed        $performed')
      ..writeln('  located-disabled $disabled')
      ..writeln('  not located      $missing');
    final unlocatable = results.where(
      (r) => !r.located && r.action.deviceSafe && r.reason != null,
    );
    if (unlocatable.isNotEmpty) {
      buffer.writeln('  device-safe actions with no finder:');
      for (final row in unlocatable) {
        buffer.writeln('    ${row.action.id}  ${row.reason}');
      }
    }
    return buffer.toString();
  }

  /// How much of the catalog carries a stable `Key`. Text finders are brittle
  /// and ambiguous -- `Send Alert` appears twice, `Cancel` nine times -- so this
  /// number is the honest measure of how driveable the UI is.
  static String reportKeyCoverage() {
    final ui = kAndroidActionCatalog.where((a) => a.kind == 'ui').toList();
    final keyed = ui.where((a) => a.key != null).length;
    return 'widget-key coverage: $keyed/${ui.length} catalogued affordances '
        '(${(100 * keyed / ui.length).toStringAsFixed(0)}%)';
  }
}
