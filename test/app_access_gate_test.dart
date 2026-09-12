import 'dart:io';

import 'package:audio_dashcam/main.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('app access routing', () {
    test('signed-out state always resolves to authentication', () {
      for (final onboardingComplete in [false, true]) {
        for (final voiceUnlockEnabled in [false, true]) {
          for (final voiceUnlockLocked in [false, true]) {
            expect(
              resolveAppAccessDestination(
                isSignedIn: false,
                onboardingComplete: onboardingComplete,
                voiceUnlockEnabled: voiceUnlockEnabled,
                voiceUnlockLocked: voiceUnlockLocked,
                accountRecoveryPending: true,
              ),
              AppAccessDestination.authentication,
            );
          }
        }
      }
    });

    test('authenticated state preserves onboarding and voice-lock order', () {
      expect(
        resolveAppAccessDestination(
          isSignedIn: true,
          onboardingComplete: false,
          voiceUnlockEnabled: true,
          voiceUnlockLocked: true,
          accountRecoveryPending: false,
        ),
        AppAccessDestination.onboarding,
      );
      expect(
        resolveAppAccessDestination(
          isSignedIn: true,
          onboardingComplete: true,
          voiceUnlockEnabled: true,
          voiceUnlockLocked: true,
          accountRecoveryPending: false,
        ),
        AppAccessDestination.voiceUnlock,
      );
      expect(
        resolveAppAccessDestination(
          isSignedIn: true,
          onboardingComplete: true,
          voiceUnlockEnabled: true,
          voiceUnlockLocked: false,
          accountRecoveryPending: false,
        ),
        AppAccessDestination.application,
      );
    });

    test('Configuration does not contain an authentication form', () {
      final source = File('lib/main.dart').readAsStringSync();
      final accountSectionStart = source.indexOf(
        'class _AccountSection extends StatefulWidget',
      );
      final nextSectionStart = source.indexOf(
        'class _TransferPolicySection extends StatefulWidget',
        accountSectionStart,
      );
      expect(accountSectionStart, greaterThanOrEqualTo(0));
      expect(nextSectionStart, greaterThan(accountSectionStart));

      final accountSection = source.substring(
        accountSectionStart,
        nextSectionStart,
      );
      expect(accountSection, isNot(contains('SupabaseAuthForm(')));
      expect(accountSection, isNot(contains('SupabaseMfaGate(')));
      expect(accountSection, contains("'Sign out'"));

      final intelligenceTab = source.indexOf("label: 'Intelligence'");
      final deleteAccountTab = source.indexOf("label: 'Delete account'");
      expect(intelligenceTab, greaterThanOrEqualTo(0));
      expect(deleteAccountTab, greaterThan(intelligenceTab));
      expect(
        source.substring(deleteAccountTab, accountSectionStart),
        contains('children: [accountDeletionSection!]'),
      );
    });

    test('desktop workspace also fails closed behind account access', () {
      final source = File('lib/main_desktop.dart').readAsStringSync();
      expect(source, contains("if (!vm.isSignedIn)"));
      expect(source, contains("ValueKey('desktop-account-access-gate')"));
      expect(source, isNot(contains('_showSignInDialog')));

      final rootStart = source.indexOf(
        'class _DesktopRoot extends StatefulWidget',
      );
      final authCheck = source.indexOf('if (!vm.isSignedIn)', rootStart);
      final consentCheck = source.indexOf('if (!consented)', authCheck);
      expect(rootStart, greaterThanOrEqualTo(0));
      expect(authCheck, greaterThan(rootStart));
      expect(consentCheck, greaterThan(authCheck));

      final gateStart = source.indexOf(
        'class _DesktopAccountAccessGate extends StatefulWidget',
      );
      expect(gateStart, greaterThanOrEqualTo(0));
      expect(rootStart, greaterThan(gateStart));
      final gate = source.substring(gateStart, rootStart);
      expect(gate, contains('SupabaseAuthForm('));
      expect(gate, contains('SupabaseMfaGate('));
    });
  });
}
