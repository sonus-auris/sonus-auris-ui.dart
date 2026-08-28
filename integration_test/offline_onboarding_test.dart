import 'package:audio_dashcam/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  for (final viewport in const {
    'portrait mobile web': Size(390, 844),
    'landscape mobile web': Size(844, 390),
  }.entries) {
    testWidgets(
      '${viewport.key} debug override does not bypass the account access gate',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = viewport.value;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        SharedPreferences.setMockInitialValues({});
        await tester.pumpWidget(const AudioDashcamRoot());

        await _pumpUntil(
          tester,
          find.byKey(const ValueKey('signed-out-auth-page')),
        );
        expect(find.text('Sign in or create your account'), findsOneWidget);
        expect(find.byType(TextField), findsAtLeastNWidgets(1));
        expect(find.textContaining('Password'), findsNothing);
        expect(find.text('Continue offline (development)'), findsNothing);
        expect(find.byType(SettingsPage), findsNothing);
        expect(tester.takeException(), isNull);
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }
}

Future<void> _pumpUntil(
  WidgetTester tester,
  Finder finder, {
  Duration timeout = const Duration(seconds: 45),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 250));
    final startupError = find.byType(ErrorPage);
    if (startupError.evaluate().isNotEmpty) {
      final page = tester.widget<ErrorPage>(startupError.first);
      fail('Sonus Auris startup failed during offline E2E: ${page.error}');
    }
    if (finder.evaluate().isNotEmpty) {
      return;
    }
  }
  fail('Timed out waiting for ${finder.describeMatch(Plurality.many)}.');
}
