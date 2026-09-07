// Privacy boundary for always-listening voice commands.
import 'voice_limits.dart';

/// Why an ambient transcript was refused before intent parsing.
///
/// This enum is deliberately metadata-only: callers can count bounded outcomes
/// without logging the trigger phrase, command text, or surrounding speech.
enum WakePhraseRejectionReason {
  emptyTranscript,
  missingWakePhrase,
  emptyCommand,
  duplicateCommand,
}

/// Result of evaluating one locally recognized transcript.
class WakePhraseDecision {
  const WakePhraseDecision._({
    required this.accepted,
    required this.commandText,
    this.rejectionReason,
  });

  const WakePhraseDecision.accepted(String commandText)
    : this._(accepted: true, commandText: commandText);

  const WakePhraseDecision.rejected(WakePhraseRejectionReason reason)
    : this._(
        accepted: false,
        commandText: '',
        rejectionReason: reason,
      );

  final bool accepted;

  /// Normalized command text with the wake phrase removed.
  /// Empty for every rejected decision so ambient speech is not retained.
  final String commandText;
  final WakePhraseRejectionReason? rejectionReason;
}

/// Local, deterministic gate between passive speech recognition and command
/// parsing/execution.
///
/// The gate never receives raw audio and performs no network work. It requires
/// an exact leading phrase followed by a token boundary, strips that phrase,
/// rejects empty commands, and suppresses an immediate replay of the same
/// command. Trigger phrases remain in memory only and must not be logged.
class WakePhraseGate {
  WakePhraseGate({
    List<String> phrases = standardPhrases,
    this.replayWindow = const Duration(seconds: 2),
    DateTime Function()? now,
    bool enabled = true,
  }) : _enabled = enabled,
       _now = now ?? DateTime.now,
       _phrases = _normalizePhrases(phrases) {
    if (_enabled && _phrases.isEmpty) {
      throw ArgumentError.value(
        phrases,
        'phrases',
        'At least one non-empty wake phrase is required when enabled.',
      );
    }
    if (replayWindow.isNegative) {
      throw ArgumentError.value(
        replayWindow,
        'replayWindow',
        'Replay window cannot be negative.',
      );
    }
  }

  /// Safe defaults intentionally require two words. A user may enroll a
  /// shorter phrase explicitly, but passive listening must not treat ordinary
  /// words beginning with "sonus" or "auris" as commands.
  static const List<String> standardPhrases = ['hey sonus', 'hey auris'];

  factory WakePhraseGate.disabled() => WakePhraseGate(
    phrases: const [],
    replayWindow: Duration.zero,
    enabled: false,
  );

  final bool _enabled;
  final List<String> _phrases;
  final Duration replayWindow;
  final DateTime Function() _now;

  String? _lastAcceptedCommandKey;
  DateTime? _lastAcceptedAtUtc;

  bool get enabled => _enabled;
  List<String> get phrases => List.unmodifiable(_phrases);

  /// Evaluates [transcript] without retaining rejected ambient speech.
  ///
  /// [allowBareFollowUp] is for a short, already-established dialogue turn such
  /// as "pause recording" -> "for how long?" -> "ten minutes". The dispatcher
  /// enables it only while its bounded follow-up window remains live.
  WakePhraseDecision evaluate(
    String transcript, {
    bool allowBareFollowUp = false,
  }) {
    final normalized = _normalize(transcript);
    if (normalized.isEmpty) {
      return const WakePhraseDecision.rejected(
        WakePhraseRejectionReason.emptyTranscript,
      );
    }

    if (!_enabled || allowBareFollowUp) {
      return WakePhraseDecision.accepted(normalized);
    }

    for (final phrase in _phrases) {
      final command = _stripLeadingPhrase(normalized, phrase);
      if (command == null) {
        continue;
      }
      if (command.isEmpty) {
        return const WakePhraseDecision.rejected(
          WakePhraseRejectionReason.emptyCommand,
        );
      }
      final replayKey = _commandReplayKey(command);
      if (_isImmediateReplay(replayKey)) {
        return const WakePhraseDecision.rejected(
          WakePhraseRejectionReason.duplicateCommand,
        );
      }
      _lastAcceptedCommandKey = replayKey;
      _lastAcceptedAtUtc = _now().toUtc();
      return WakePhraseDecision.accepted(command);
    }

    return const WakePhraseDecision.rejected(
      WakePhraseRejectionReason.missingWakePhrase,
    );
  }

  bool _isImmediateReplay(String commandKey) {
    if (replayWindow == Duration.zero ||
        _lastAcceptedCommandKey != commandKey) {
      return false;
    }
    final last = _lastAcceptedAtUtc;
    if (last == null) {
      return false;
    }
    final now = _now().toUtc();
    final elapsed = now.difference(last);
    if (elapsed.isNegative) {
      // A wall-clock rollback must neither permit an immediate duplicate nor
      // hold the gate closed until the old clock value catches up. Reject this
      // replay and re-anchor the bounded window at the new observed time.
      _lastAcceptedAtUtc = now;
      return true;
    }
    return elapsed < replayWindow;
  }

  static String? _stripLeadingPhrase(String transcript, String phrase) {
    if (!transcript.startsWith(phrase)) {
      return null;
    }
    if (transcript.length == phrase.length) {
      return '';
    }
    final suffix = transcript.substring(phrase.length);
    // Exact token boundary: "hey sonusset a timer" and "auristotle" are not
    // wake phrases. Punctuation and whitespace are accepted separators.
    if (!RegExp(r'^[\s,.;:!?—–-]').hasMatch(suffix)) {
      return null;
    }
    return suffix.replaceFirst(RegExp(r'^[\s,.;:!?—–-]+'), '').trim();
  }

  static String _commandReplayKey(String command) {
    // Speech recognizers may add or remove harmless punctuation between two
    // callbacks. Canonicalize those separators for replay detection while
    // retaining the original normalized command text for intent parsing.
    return command
        .replaceAll(RegExp(r'[\s,.;:!?—–-]+'), ' ')
        .trim();
  }

  static String _normalize(String input) {
    return VoiceLimits.clip(input, VoiceLimits.maxTranscriptChars)
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'\s+'), ' ');
  }

  static List<String> _normalizePhrases(List<String> phrases) {
    final unique = <String>{};
    for (final phrase in phrases) {
      final normalized = _normalize(phrase);
      if (normalized.isNotEmpty) {
        unique.add(normalized);
      }
    }
    final ordered = unique.toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    return List.unmodifiable(ordered);
  }
}
