// Build-time configuration for the Sonus Auris console.

/// Console app version reported in the `devices` heartbeat row.
const String kConsoleVersion = '1.0.0';

/// Dedicated native callback so installing the viewer console cannot steal
/// magic links from the recorder app, which owns `sonusauris://`.
const String kNativeConsoleAuthRedirect = 'sonusauris-console://auth/callback';

/// Compile-time configuration, injected with `--dart-define` (see
/// `scripts/with-flags` and `.cli-flags.toml`):
///
/// ```sh
/// flutter run -d chrome \
///   --dart-define=SONUS_SUPABASE_URL=https://<project>.supabase.co \
///   --dart-define=SONUS_SUPABASE_ANON_KEY=sb_publishable_... \
///   --dart-define=SONUS_STRIPE_PAYMENT_LINK=https://buy.stripe.com/...
/// ```
class ConsoleConfig {
  const ConsoleConfig({
    required this.supabaseUrl,
    required this.supabaseAnonKey,
    this.backendBaseUrl = '',
    this.authRedirectUrl = '',
    this.stripePaymentLink = '',
    this.authRedirectUrl = 'sonusauris-console://auth/callback',
  });

  /// Reads the compile-time environment.
  const ConsoleConfig.fromEnvironment()
    : supabaseUrl = const String.fromEnvironment('SONUS_SUPABASE_URL'),
      supabaseAnonKey = const String.fromEnvironment('SONUS_SUPABASE_ANON_KEY'),
      backendBaseUrl = const String.fromEnvironment('SONUS_BACKEND_URL'),
      authRedirectUrl = const String.fromEnvironment('SONUS_AUTH_REDIRECT_URL'),
      stripePaymentLink = const String.fromEnvironment(
        'SONUS_STRIPE_PAYMENT_LINK',
      ),
      authRedirectUrl = const String.fromEnvironment(
        'SONUS_AUTH_REDIRECT_URL',
        defaultValue: 'sonusauris-console://auth/callback',
      );

  /// Supabase project URL, e.g. `https://abc.supabase.co`.
  final String supabaseUrl;

  /// Supabase anon/publishable key. Never a secret or service-role key —
  /// every client enforces this at request time via the shared key policy.
  final String supabaseAnonKey;

  /// Rust API origin used to invalidate opaque device tokens during revocation.
  /// Empty is valid for a Supabase-only local console.
  final String backendBaseUrl;

  /// Approved callback that receives a one-time Supabase PKCE code. When
  /// empty, web uses its current HTTP(S) location and native desktop uses
  /// [kNativeConsoleAuthRedirect].
  final String authRedirectUrl;

  /// Stripe Checkout payment-link URL used by the Billing screen on web and
  /// desktop only. Empty disables the upgrade button ("Payments not
  /// configured").
  final String stripePaymentLink;

  /// Exact application URI registered with Supabase and the operating system
  /// for passwordless magic-link callbacks.
  final String authRedirectUrl;

  bool get isConfigured =>
      supabaseUrl.trim().isNotEmpty && supabaseAnonKey.trim().isNotEmpty;

  Uri get authRedirectUri {
    final uri = Uri.parse(authRedirectUrl.trim());
    if (!uri.hasScheme || uri.host.isEmpty) {
      throw const FormatException(
        'The auth redirect URL must include a scheme and host.',
      );
    }
    if (uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) {
      throw const FormatException(
        'The auth redirect URL must not contain credentials, a query, or a fragment.',
      );
    }
    return uri;
  }
}
