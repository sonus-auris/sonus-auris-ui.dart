// The on-device action matrix.
//
// Runs on the emulator and on a physical handset over wireless debugging.
// Launched by `scripts/device-lab/prove-android.sh`, which builds the APK with
// the right `--dart-define`s, grants RECORD_AUDIO and POST_NOTIFICATIONS out of
// band, and drives this through `flutter drive` (not `flutter test`, for the
// bounded host handshake reason documented in
// `scripts/emulator/grant-then-run-integration.sh`).
//
// Four groups, in increasing cost:
//
//   1. catalog currency  -- the generated catalog matches the app that is running
//   2. reachability      -- every device-safe affordance can be found and tapped
//   3. ordered pairs     -- a sampled subset of the model's pair corpus, in order
//   4. counterexamples   -- the eight defect traces, as far as the UI can drive them
//
// Group 2 is the one that turns "we have a catalog" into "every action was
// exercised on a real handset". It fails when a device-safe affordance has no
// working finder, because an affordance that cannot be located cannot be tested,
// and a matrix that silently skips it is reporting a number it has not earned.
//
// Config, all compile-time (`AppConfig` reads `String.fromEnvironment`):
//   SONUS_MATRIX_ALLOW_DESTRUCTIVE   default false
//   SONUS_MATRIX_ALLOW_EXTERNAL      default false
//   SONUS_MATRIX_PAIR_SAMPLE         default 40
//   SONUS_MATRIX_REQUIRE_SIGNED_IN   default false

import 'dart:convert';
import 'dart:io';

import 'package:audio_dashcam/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/android_action_driver.dart';
import 'support/generated_action_catalog.dart';

const bool _allowDestructive = bool.fromEnvironment(
  'SONUS_MATRIX_ALLOW_DESTRUCTIVE',
);
const bool _allowExternal = bool.fromEnvironment('SONUS_MATRIX_ALLOW_EXTERNAL');
const int _pairSample = int.fromEnvironment(
  'SONUS_MATRIX_PAIR_SAMPLE',
  defaultValue: 40,
);
const bool _requireSignedIn = bool.fromEnvironment(
  'SONUS_MATRIX_REQUIRE_SIGNED_IN',
);

Map<String, dynamic>? _corpus(String name) {
  final file = File('test/generated/$name');
  if (!file.existsSync()) return null;
  return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  Future<AndroidActionDriver> launch(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await tester.pumpWidget(const AudioDashcamRoot());
    final driver = AndroidActionDriver(tester);
    await driver.pump(const Duration(seconds: 6));
    return driver;
  }

  group('catalog currency', () {
    testWidgets('the generated catalog is non-empty and self-consistent', (
      tester,
    ) async {
      expect(kAndroidActionCatalog, isNotEmpty);
      expect(kAbstractAlphabet, isNotEmpty);
      final ids = kAndroidActionCatalog.map((a) => a.id).toSet();
      expect(
        ids.length,
        kAndroidActionCatalog.length,
        reason: 'duplicate action ids in the generated catalog',
      );
      for (final action in kAndroidActionCatalog) {
        expect(
          kAbstractAlphabet,
          contains(action.abstract),
          reason: '${action.id} names an abstract action outside the alphabet',
        );
      }
      debugPrint(AndroidActionDriver.reportKeyCoverage());
    }, timeout: const Timeout(Duration(minutes: 2)));
  });

  group('reachability', () {
    testWidgets('every device-safe affordance can be located and driven', (
      tester,
    ) async {
      final driver = await launch(tester);

      // A signed-out build can only reach the auth gate, so most surfaces are
      // legitimately unreachable. The runner sets SONUS_MATRIX_REQUIRE_SIGNED_IN
      // when it has a session and wants the whole shell covered.
      final signedIn = find.byType(NavigationBar).evaluate().isNotEmpty ||
          find.byType(NavigationRail).evaluate().isNotEmpty;
      if (_requireSignedIn && !signedIn) {
        fail(
          'SONUS_MATRIX_REQUIRE_SIGNED_IN was set but the app is on the '
          'signed-out gate. Sign in on the device first, or drop the flag.',
        );
      }

      final scope = kAndroidActionCatalog.where((action) {
        if (action.kind != 'ui') return false;
        if (!signedIn) {
          // Only the gates are reachable.
          return const {'auth_gate', 'auth_form', 'mfa_gate', 'onboarding'}
              .contains(action.surface);
        }
        return true;
      }).toList();

      expect(
        scope,
        isNotEmpty,
        reason: 'no affordance is in scope, which means the app never rendered',
      );

      for (final action in scope) {
        await driver.drive(
          action,
          allowDestructive: _allowDestructive,
          allowExternal: _allowExternal,
        );
      }

      final summary = driver.summary();
      debugPrint(summary);
      binding.reportData = <String, dynamic>{
        'action_matrix_summary': summary,
        'performed': driver.results.where((r) => r.performed).length,
        'scope': scope.length,
      };

      final unlocatable = driver.results
          .where((r) => !r.located && r.action.deviceSafe && r.reason != null)
          .toList();
      expect(
        unlocatable,
        isEmpty,
        reason:
            '${unlocatable.length} device-safe affordance(s) could not be '
            'located on screen. An affordance with no working finder cannot be '
            'tested, and counting it as covered would be false. Add a Key at '
            'each site listed below.\n$summary',
      );
    }, timeout: const Timeout(Duration(minutes: 30)));
  });

  group('ordered pairs', () {
    testWidgets('a sample of the model pair corpus replays through the UI', (
      tester,
    ) async {
      final pairs = _corpus('action_pairs.json');
      if (pairs == null) {
        markTestSkipped(
          'test/generated/action_pairs.json is missing; run '
          'python3 formal/android_action_model.py --emit-corpus',
        );
        return;
      }

      // Map abstract action -> a device-safe affordance that realises it.
      final realisers = <String, CatalogAction>{};
      for (final action in kAndroidActionCatalog) {
        if (action.kind != 'ui' || !action.deviceSafe) continue;
        realisers.putIfAbsent(action.abstract, () => action);
      }

      final traces = (pairs['traces'] as Map<String, dynamic>).entries
          .where(
            (entry) => (entry.value as List)
                .cast<String>()
                .every(realisers.containsKey),
          )
          .take(_pairSample)
          .toList();

      if (traces.isEmpty) {
        markTestSkipped(
          'no pair trace is fully realisable by device-safe affordances. '
          'Most of the alphabet is platform events and destructive actions, '
          'which the headless matrix and the adb layer cover instead.',
        );
        return;
      }

      final failures = <String>[];
      for (final entry in traces) {
        final driver = await launch(tester);
        for (final abstract in (entry.value as List).cast<String>()) {
          final result = await driver.drive(
            realisers[abstract]!,
            allowDestructive: _allowDestructive,
            allowExternal: _allowExternal,
          );
          if (!result.located) {
            failures.add('${entry.key}: $abstract -> ${result.reason}');
            break;
          }
        }
      }
      expect(failures, isEmpty, reason: failures.join('\n'));
    }, timeout: const Timeout(Duration(minutes: 30)));
  });

  group('defect counterexamples', () {
    testWidgets('the UI-drivable prefix of each counterexample executes', (
      tester,
    ) async {
      final corpus = _corpus('action_counterexamples.json');
      if (corpus == null) {
        markTestSkipped('test/generated/action_counterexamples.json is missing');
        return;
      }
      final realisers = <String, CatalogAction>{};
      for (final action in kAndroidActionCatalog) {
        if (action.kind != 'ui' || !action.deviceSafe) continue;
        realisers.putIfAbsent(action.abstract, () => action);
      }

      final report = StringBuffer();
      final counterexamples =
          corpus['counterexamples'] as Map<String, dynamic>;
      for (final entry in counterexamples.entries) {
        final trace = (entry.value as List).cast<String>();
        final drivable = trace.takeWhile(realisers.containsKey).toList();
        report.writeln(
          '${entry.key}: ${drivable.length}/${trace.length} actions are '
          'UI-drivable${drivable.length < trace.length ? " (stops at ${trace[drivable.length]})" : ""}',
        );
        if (drivable.isEmpty) continue;
        final driver = await launch(tester);
        for (final abstract in drivable) {
          await driver.drive(
            realisers[abstract]!,
            allowDestructive: _allowDestructive,
            allowExternal: _allowExternal,
          );
        }
      }
      // Reported, not asserted: most counterexamples need a platform event that
      // only adb can produce (FGS_TIMEOUT, PERM_REVOKE_MIC_WHILE_RUNNING,
      // PROCESS_DEATH). `prove-android.sh` drives those around this suite.
      debugPrint(report.toString());
      binding.reportData = <String, dynamic>{
        ...?binding.reportData,
        'counterexample_drivability': report.toString(),
      };
    }, timeout: const Timeout(Duration(minutes: 20)));
  });
}
