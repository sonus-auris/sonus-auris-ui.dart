import 'package:flutter_test/flutter_test.dart';
import 'package:sonus_auris_console/src/config/console_config.dart';

void main() {
  const base = ConsoleConfig(
    supabaseUrl: 'https://example.supabase.co',
    supabaseAnonKey: 'sb_publishable_test',
  );

  group('ConsoleConfig.authRedirectUri', () {
    test('uses the dedicated native callback when no override is configured', () {
      expect(base.authRedirectUri.toString(), kNativeConsoleAuthRedirect);
    });

    test('accepts an explicit callback with a scheme and host', () {
      const config = ConsoleConfig(
        supabaseUrl: 'https://example.supabase.co',
        supabaseAnonKey: 'sb_publishable_test',
        authRedirectUrl: 'https://console.sonusauris.app/auth/callback',
      );

      expect(
        config.authRedirectUri,
        Uri.parse('https://console.sonusauris.app/auth/callback'),
      );
    });

    test('rejects callback URLs without a host', () {
      const config = ConsoleConfig(
        supabaseUrl: 'https://example.supabase.co',
        supabaseAnonKey: 'sb_publishable_test',
        authRedirectUrl: 'sonusauris-console:auth/callback',
      );

      expect(config.authRedirectUri, throwsFormatException);
    });

    test('rejects credentials in callback URLs', () {
      const config = ConsoleConfig(
        supabaseUrl: 'https://example.supabase.co',
        supabaseAnonKey: 'sb_publishable_test',
        authRedirectUrl: 'https://user@example.com/auth/callback',
      );

      expect(config.authRedirectUri, throwsFormatException);
    });

    test('rejects query and fragment data in callback URLs', () {
      for (final redirect in <String>[
        'https://console.sonusauris.app/auth/callback?code=unexpected',
        'https://console.sonusauris.app/auth/callback#token',
      ]) {
        final config = ConsoleConfig(
          supabaseUrl: 'https://example.supabase.co',
          supabaseAnonKey: 'sb_publishable_test',
          authRedirectUrl: redirect,
        );

        expect(config.authRedirectUri, throwsFormatException);
      }
    });
  });
}
