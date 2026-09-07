import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/supabase_key_policy.dart';

/// Supabase's supported email-OTP length range. Production remains pinned to
/// six digits for a consistent user experience, but the client accepts the
/// full supported range so an auth-configuration drift cannot lock out every
/// user.
const int supabaseEmailOtpMinimumLength = 6;
const int supabaseEmailOtpMaximumLength = 10;
const String supabaseEmailOtpValidationMessage =
    'Enter the 6–10 digit code from the email.';

/// Shared, validated passwordless Supabase sign-in form used by the app-level
/// authentication gate and first-run onboarding. A single email-code flow
/// covers both sign-in and sign-up (an unknown address gets an account the
/// moment its first code is verified).
///
/// The code step requires the hosted Supabase confirmation and magic-link
/// templates to render `{{ .Token }}` only. Current sign-in emails must not
/// contain a clickable authentication link.
class SupabaseAuthForm extends StatefulWidget {
  const SupabaseAuthForm({
    super.key,
    required this.emailController,
    required this.codeController,
    required this.onRequestCode,
    required this.onSubmitCode,
    this.supabaseUrlController,
    this.supabaseAnonKeyController,
    this.showProjectConfiguration = false,
    this.enabled = true,
  });

  final TextEditingController emailController;
  final TextEditingController codeController;
  final TextEditingController? supabaseUrlController;
  final TextEditingController? supabaseAnonKeyController;

  /// Emails the one-time code. Returns true when the code was sent, which
  /// reveals the code field; false leaves the form on the email step (the
  /// caller surfaces why).
  final Future<bool> Function(String email) onRequestCode;

  /// Redeems the emailed code, signing the user in (or creating the account on
  /// first use).
  final Future<void> Function(String email, String code) onSubmitCode;

  final bool showProjectConfiguration;
  final bool enabled;

  @override
  State<SupabaseAuthForm> createState() => _SupabaseAuthFormState();
}

enum _Busy { none, request, verify }

class _SupabaseAuthFormState extends State<SupabaseAuthForm> {
  final _formKey = GlobalKey<FormState>();
  bool _attempted = false;
  bool _codeSent = false;
  _Busy _busy = _Busy.none;
  String? _inlineError;

  bool get _isBusy => _busy != _Busy.none;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.enabled && !_isBusy;
    return Form(
      key: _formKey,
      autovalidateMode: _attempted
          ? AutovalidateMode.onUserInteraction
          : AutovalidateMode.disabled,
      child: AutofillGroup(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: _codeSent
              ? _codeStep(context, enabled)
              : _emailStep(context, enabled),
        ),
      ),
    );
  }

  List<Widget> _emailStep(BuildContext context, bool enabled) {
    final theme = Theme.of(context);
    return [
      if (widget.showProjectConfiguration) ...[
        _ProjectConfigurationFields(
          urlController: widget.supabaseUrlController,
          anonKeyController: widget.supabaseAnonKeyController,
          enabled: enabled,
        ),
        const SizedBox(height: 16),
      ],
      TextFormField(
        key: const ValueKey('supabase-email-field'),
        controller: widget.emailController,
        enabled: enabled,
        autofillHints: const [AutofillHints.username, AutofillHints.email],
        autocorrect: false,
        enableSuggestions: false,
        keyboardType: TextInputType.emailAddress,
        textInputAction: TextInputAction.done,
        validator: validateAccountEmail,
        onFieldSubmitted: enabled ? (_) => _requestCode() : null,
        decoration: const InputDecoration(
          labelText: 'Email',
          hintText: 'you@example.com',
          prefixIcon: Icon(Icons.alternate_email),
        ),
      ),
      const SizedBox(height: 8),
      Text(
        'New here? Signing in creates your account automatically.',
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
      if (_inlineError != null) _errorBox(context),
      const SizedBox(height: 16),
      SizedBox(
        width: double.infinity,
        child: FilledButton.icon(
          key: const ValueKey('supabase-request-button'),
          onPressed: enabled ? _requestCode : null,
          icon: _busy == _Busy.request
              ? _spinner
              : const Icon(Icons.mark_email_read_outlined),
          label: Text(
            _busy == _Busy.request ? 'Sending…' : 'Email me a sign-in code',
          ),
        ),
      ),
    ];
  }

  List<Widget> _codeStep(BuildContext context, bool enabled) {
    final theme = Theme.of(context);
    final email = widget.emailController.text.trim();
    return [
      Text('Enter your sign-in code', style: theme.textTheme.titleSmall),
      const SizedBox(height: 4),
      Text(
        email.isEmpty
            ? 'We emailed you a sign-in code. Enter it to continue.'
            : 'We emailed a sign-in code to $email. Enter it to continue.',
        style: theme.textTheme.bodySmall,
      ),
      const SizedBox(height: 16),
      TextFormField(
        key: const ValueKey('supabase-code-field'),
        controller: widget.codeController,
        enabled: enabled,
        autofocus: true,
        autofillHints: const [AutofillHints.oneTimeCode],
        autocorrect: false,
        enableSuggestions: false,
        keyboardType: TextInputType.number,
        textInputAction: TextInputAction.done,
        maxLength: supabaseEmailOtpMaximumLength,
        inputFormatters: [
          FilteringTextInputFormatter.digitsOnly,
          LengthLimitingTextInputFormatter(supabaseEmailOtpMaximumLength),
        ],
        validator: validateEmailOtpCode,
        onFieldSubmitted: enabled ? (_) => _submitCode() : null,
        decoration: const InputDecoration(
          labelText: 'Sign-in code',
          hintText: '123456',
          prefixIcon: Icon(Icons.pin_outlined),
          counterText: '',
        ),
      ),
      if (_inlineError != null) _errorBox(context),
      const SizedBox(height: 16),
      SizedBox(
        width: double.infinity,
        child: FilledButton.icon(
          key: const ValueKey('supabase-verify-button'),
          onPressed: enabled ? _submitCode : null,
          icon: _busy == _Busy.verify ? _spinner : const Icon(Icons.login),
          label: Text(_busy == _Busy.verify ? 'Signing in…' : 'Sign in'),
        ),
      ),
      const SizedBox(height: 4),
      Row(
        children: [
          TextButton.icon(
            key: const ValueKey('supabase-change-email-button'),
            onPressed: enabled ? _useDifferentEmail : null,
            icon: const Icon(Icons.arrow_back, size: 18),
            label: const Text('Use a different email'),
          ),
          const Spacer(),
          TextButton.icon(
            key: const ValueKey('supabase-resend-button'),
            onPressed: enabled ? _resendCode : null,
            icon: _busy == _Busy.request
                ? _spinner
                : const Icon(Icons.refresh, size: 18),
            label: Text(_busy == _Busy.request ? 'Sending…' : 'Resend'),
          ),
        ],
      ),
    ];
  }

  Widget get _spinner => const SizedBox.square(
    dimension: 18,
    child: CircularProgressIndicator(strokeWidth: 2),
  );

  Widget _errorBox(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Semantics(
        liveRegion: true,
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.errorContainer,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            _inlineError!,
            style: TextStyle(
              color: Theme.of(context).colorScheme.onErrorContainer,
            ),
          ),
        ),
      ),
    );
  }

  void _queueErrorToast(String message) {
    if (!mounted || message.trim().isEmpty) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          key: const ValueKey('auth-validation-toast'),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 8),
          showCloseIcon: true,
          content: Semantics(
            label: 'Authentication error: $message',
            liveRegion: true,
            child: Text('Fix before continuing: $message'),
          ),
        ),
      );
    });
  }

  String _emailStepValidationError() {
    final emailError = validateAccountEmail(widget.emailController.text);
    if (emailError != null) {
      return emailError;
    }
    if (widget.showProjectConfiguration) {
      final urlError = validateSupabaseProjectUrl(
        widget.supabaseUrlController?.text,
      );
      if (urlError != null) {
        return urlError;
      }
      final keyError = validateSupabaseAnonKey(
        widget.supabaseAnonKeyController?.text,
      );
      if (keyError != null) {
        return keyError;
      }
    }
    return 'Check the highlighted account fields.';
  }

  Future<void> _requestCode() async {
    if (_isBusy || !widget.enabled) {
      return;
    }
    // Drop any stale code from a previous attempt before starting a new flow.
    widget.codeController.clear();
    setState(() {
      _attempted = true;
      _inlineError = null;
    });
    if (!(_formKey.currentState?.validate() ?? false)) {
      _queueErrorToast(_emailStepValidationError());
      return;
    }
    await _sendCode();
  }

  Future<void> _resendCode() async {
    if (_isBusy || !widget.enabled) {
      return;
    }
    setState(() => _inlineError = null);
    await _sendCode();
  }

  Future<void> _sendCode() async {
    setState(() => _busy = _Busy.request);
    final email = widget.emailController.text.trim();
    try {
      final sent = await widget.onRequestCode(email);
      if (mounted && sent) {
        setState(() {
          _codeSent = true;
          // Don't flag the freshly revealed, still-empty code field as invalid.
          _attempted = false;
        });
      }
    } catch (error) {
      if (mounted) {
        final message = describeAuthError(error);
        setState(() => _inlineError = message);
        _queueErrorToast(message);
      }
    } finally {
      if (mounted) {
        setState(() => _busy = _Busy.none);
      }
    }
  }

  Future<void> _submitCode() async {
    if (_isBusy || !widget.enabled) {
      return;
    }
    setState(() {
      _attempted = true;
      _inlineError = null;
    });
    if (!(_formKey.currentState?.validate() ?? false)) {
      _queueErrorToast(
        validateEmailOtpCode(widget.codeController.text) ??
            'Check the highlighted sign-in code.',
      );
      return;
    }
    setState(() => _busy = _Busy.verify);
    final email = widget.emailController.text.trim();
    final code = widget.codeController.text.trim();
    try {
      await widget.onSubmitCode(email, code);
    } catch (error) {
      if (mounted) {
        final message = describeAuthError(error);
        setState(() => _inlineError = message);
        _queueErrorToast(message);
      }
    } finally {
      if (mounted) {
        setState(() => _busy = _Busy.none);
      }
    }
  }

  void _useDifferentEmail() {
    if (_isBusy) {
      return;
    }
    widget.codeController.clear();
    setState(() {
      _codeSent = false;
      _attempted = false;
      _inlineError = null;
    });
  }
}

class _ProjectConfigurationFields extends StatelessWidget {
  const _ProjectConfigurationFields({
    required this.urlController,
    required this.anonKeyController,
    required this.enabled,
  });

  final TextEditingController? urlController;
  final TextEditingController? anonKeyController;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Theme.of(context).colorScheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Supabase project connection',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const SizedBox(height: 4),
          Text(
            'This development build has no bundled project. Enter the public '
            'project URL and publishable or anon key; never use a service-role key.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 12),
          TextFormField(
            key: const ValueKey('supabase-url-field'),
            controller: urlController,
            enabled: enabled,
            autocorrect: false,
            enableSuggestions: false,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.next,
            validator: validateSupabaseProjectUrl,
            decoration: const InputDecoration(
              labelText: 'Project URL',
              hintText: 'https://your-project.supabase.co',
              prefixIcon: Icon(Icons.link),
            ),
          ),
          const SizedBox(height: 12),
          TextFormField(
            key: const ValueKey('supabase-anon-key-field'),
            controller: anonKeyController,
            enabled: enabled,
            autocorrect: false,
            enableSuggestions: false,
            obscureText: true,
            textInputAction: TextInputAction.next,
            validator: validateSupabaseAnonKey,
            decoration: const InputDecoration(
              labelText: 'Publishable or anon key',
              prefixIcon: Icon(Icons.key_outlined),
            ),
          ),
        ],
      ),
    );
  }
}

String? validateAccountEmail(String? value) {
  final email = value?.trim() ?? '';
  if (email.isEmpty) {
    return 'Enter your email address.';
  }
  final at = email.indexOf('@');
  final lastAt = email.lastIndexOf('@');
  if (at <= 0 ||
      at != lastAt ||
      at == email.length - 1 ||
      email.length > 320 ||
      email.runes.any((rune) => rune <= 0x20 || rune == 0x7f)) {
    return 'Enter a valid email address.';
  }
  return null;
}

String? validateEmailOtpCode(String? value) {
  final code = value?.trim() ?? '';
  if (code.length < supabaseEmailOtpMinimumLength ||
      code.length > supabaseEmailOtpMaximumLength ||
      !code.runes.every((rune) => rune >= 0x30 && rune <= 0x39)) {
    return supabaseEmailOtpValidationMessage;
  }
  return null;
}

String? validateSupabaseProjectUrl(String? value) {
  final raw = value?.trim() ?? '';
  if (raw.isEmpty) {
    return 'Enter the Supabase project URL.';
  }
  final uri = Uri.tryParse(raw);
  if (uri == null ||
      uri.host.isEmpty ||
      !uri.hasScheme ||
      uri.userInfo.isNotEmpty) {
    return 'Enter a complete project URL.';
  }
  final local = uri.host == 'localhost' || uri.host == '127.0.0.1';
  if (uri.scheme != 'https' && !(local && uri.scheme == 'http')) {
    return 'Use HTTPS (HTTP is allowed only for localhost).';
  }
  return null;
}

String? validateSupabaseAnonKey(String? value) {
  return validateSupabaseClientKey(value);
}

String describeAuthError(Object error) {
  if (error is StateError) {
    return error.message;
  }
  if (error is FormatException) {
    return error.message;
  }
  return 'Authentication failed. Check your connection and try again.';
}
