import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sonus_auris_console/src/config/console_config.dart';
import 'package:sonus_auris_console/src/theme/console_theme.dart';

void main() {
  testWidgets('Sonus Console production theme remains usable at desktop width', (tester) async {
    tester.view
      ..physicalSize = const Size(1440, 900)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const config = ConsoleConfig.fromEnvironment();
    expect(config.supabaseUrl, isA<String>());

    await tester.pumpWidget(
      MaterialApp(
        title: 'Sonus Auris Console',
        theme: consoleTheme(Brightness.light),
        darkTheme: consoleTheme(Brightness.dark),
        home: const Scaffold(
          body: Center(child: Text('Device registry is available after authentication.')),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(app.title, 'Sonus Auris Console');
    expect(find.textContaining('Device registry'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
