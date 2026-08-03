import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sonus_auris_console/src/config/console_config.dart';
import 'package:sonus_auris_console/src/models/supabase_session.dart';
import 'package:sonus_auris_console/src/services/console_controller.dart';
import 'package:sonus_auris_console/src/services/token_store.dart';
import 'package:sonus_auris_console/src/ui/console_scaffold.dart';

const _config = ConsoleConfig(
  supabaseUrl: 'https://project.example.test',
  supabaseAnonKey: 'sb_publishable_test',
  backendBaseUrl: 'https://api.example.test',
  authRedirectUrl: 'https://console.example.test/auth/callback',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('empty secure store leaves the real console signed out', (
    tester,
  ) async {
    final controller = ConsoleController(
      config: _config,
      tokenStore: _MemoryTokenStore(),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(home: ConsoleScaffold(controller: controller)),
    );
    expect(controller.phase, AuthPhase.loading);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await controller.bootstrap();
    await tester.pump();

    expect(controller.phase, AuthPhase.signedOut);
    expect(find.text('Sonus Auris'), findsOneWidget);
    expect(find.text('Sign in'), findsOneWidget);
    expect(find.widgetWithText(TextField, 'Email'), findsOneWidget);
    expect(find.text('Email me a code'), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (widget) => widget is TextField && widget.obscureText,
      ),
      findsNothing,
      reason: 'the passwordless console must never render a password field',
    );
  });

  testWidgets('email submission stays disabled until identity is valid', (
    tester,
  ) async {
    final controller = ConsoleController(
      config: _config,
      tokenStore: _MemoryTokenStore(),
    );
    addTearDown(controller.dispose);
    await controller.bootstrap();

    await tester.pumpWidget(
      MaterialApp(home: ConsoleScaffold(controller: controller)),
    );
    await tester.pump();

    FilledButton submitButton() => tester.widget<FilledButton>(
          find.widgetWithText(FilledButton, 'Email me a code'),
        );

    expect(submitButton().onPressed, isNull);
    await tester.enterText(find.byType(TextField), 'not-an-email');
    await tester.pump();
    expect(submitButton().onPressed, isNull);

    await tester.enterText(find.byType(TextField), 'owner@example.test');
    await tester.pump();
    expect(submitButton().onPressed, isNotNull);
  });

  test('auth redirects reject credentials, query strings, and fragments', () {
    for (final value in <String>[
      'https://user:secret@example.test/auth',
      'https://example.test/auth?token=secret',
      'https://example.test/auth#access_token=secret',
    ]) {
      expect(
        () => ConsoleConfig(
          supabaseUrl: _config.supabaseUrl,
          supabaseAnonKey: _config.supabaseAnonKey,
          authRedirectUrl: value,
        ).authRedirectUri,
        throwsFormatException,
      );
    }
  });

  test('pending magic-link state expires and round-trips without a session', () {
    final pending = PendingMagicLink(
      codeVerifier: 'verifier-not-a-token',
      email: 'owner@example.test',
      supabaseUrl: _config.supabaseUrl,
      redirectUrl: _config.authRedirectUrl,
      requestedAtUtc: DateTime.utc(2026, 8, 2, 12),
    );
    final decoded = PendingMagicLink.decode(pending.encode());

    expect(decoded.codeVerifier, pending.codeVerifier);
    expect(decoded.email, pending.email);
    expect(
      decoded.isExpired(now: DateTime.utc(2026, 8, 2, 12, 14, 59)),
      isFalse,
    );
    expect(
      decoded.isExpired(now: DateTime.utc(2026, 8, 2, 12, 15)),
      isTrue,
    );
  });
}

final class _MemoryTokenStore implements TokenStore {
  SupabaseSession? session;
  PendingMagicLink? pending;

  @override
  Future<void> clearPendingMagicLink() async => pending = null;

  @override
  Future<void> clearSession() async => session = null;

  @override
  Future<String> deviceInstallId() async => 'test-console-install';

  @override
  Future<PendingMagicLink?> readPendingMagicLink() async => pending;

  @override
  Future<SupabaseSession?> readSession() async => session;

  @override
  Future<void> writePendingMagicLink(PendingMagicLink value) async {
    pending = value;
  }

  @override
  Future<void> writeSession(SupabaseSession value) async {
    session = value;
  }
}
