// Routes a resolved VoiceCommand to its handler via an intent->handler registry and speaks the confirmation.
import 'package:rxdart/rxdart.dart';

import '../../models/voice_command.dart';
import 'handlers/note_command_handler.dart';
import 'handlers/recording_command_handler.dart';
import 'handlers/timer_command_handler.dart';
import 'intent_resolver.dart';
import 'voice_command_handler.dart';
import 'voice_command_parser.dart';
import 'voice_limits.dart';
import 'wake_phrase_gate.dart';

/// Speaks short confirmation phrases back to the user. The app already has
/// `RecordingFeedback.say` (flutter_tts) — adapt it to this typedef when wiring
/// the dispatcher into [AppController].
typedef SpeakCallback = Future<void> Function(String phrase);

/// The front door for voice commands: transcript in → parse → route to a
/// handler → execute → speak confirmation → emit result.
///
/// The dispatcher owns the intent→handler registry. Three handlers are wired to
/// real behavior today (timer, note/task capture, recording control). Additional
/// application/platform capabilities are supplied as real handlers. Recognized
/// intents without an executor are reported as unavailable and never as handled.
///
/// Nothing here throws: handlers are contractually fail-soft, and the dispatch
/// path catches anything they miss.
class VoiceCommandDispatcher {
  VoiceCommandDispatcher._({
    required this._resolver,
    required this._registry,
    required this._timerHandlers,
    required this._wakePhraseGate,
    required this._now,
    this._speak,
    this._minConfidence = 0.5,
  });

  /// Builds a dispatcher with the default registry.
  ///
  /// [resolver] maps transcript → [VoiceCommand]; defaults to the on-device
  /// rule-based parser. Pass an [LlmIntentResolver] (or a [FallbackIntentResolver]
  /// wrapping it) to route recognition through Vapi / an LLM instead.
  /// [noteSink] receives captured notes/tasks. Notes are enabled only when a
  /// persistent sink is supplied; the dispatcher never silently stores them in
  /// process memory.
  /// [recorderControl] wires the recording-control intents to the real engine;
  /// when omitted those intents remain unavailable. [additionalHandlers] wires
  /// real platform/app executors for the other recognized intents.
  ///
  /// [wakePhraseGate] can explicitly enable or disable passive-listening
  /// protection. When omitted, the full hands-free configuration (both recorder
  /// control and spoken feedback) automatically uses [WakePhraseGate]'s safe
  /// defaults. Direct/manual dispatcher users remain backwards compatible.
  /// [now] exists for deterministic time-boundary tests and defaults to the
  /// platform clock. A backwards clock invalidates bare follow-up authority.
  factory VoiceCommandDispatcher({
    IntentResolver? resolver,
    NoteSink? noteSink,
    RecorderControl? recorderControl,
    Iterable<VoiceCommandHandler> additionalHandlers = const [],
    void Function(VoiceTimer timer)? onTimerElapsed,
    SpeakCallback? speak,
    WakePhraseGate? wakePhraseGate,
    DateTime Function()? now,
    double minConfidence = 0.5,
  }) {
    final timerHandler = TimerCommandHandler(
      onElapsed: onTimerElapsed ?? (_) {},
    );

    final handlers = <VoiceCommandHandler>[
      timerHandler,
      if (noteSink != null) NoteCommandHandler(sink: noteSink),
      if (recorderControl != null)
        RecordingCommandHandler(control: recorderControl),
      ...additionalHandlers,
    ];

    final registry = <VoiceIntent, VoiceCommandHandler>{};
    for (final handler in handlers) {
      for (final intent in handler.intents) {
        if (intent == VoiceIntent.unknown) {
          throw ArgumentError('Handlers cannot execute the unknown intent.');
        }
        if (registry.containsKey(intent)) {
          throw ArgumentError(
            'Multiple handlers registered for ${intent.name}.',
          );
        }
        registry[intent] = handler;
      }
    }

    final effectiveNow = now ?? DateTime.now;
    final effectiveWakePhraseGate =
        wakePhraseGate ??
        (recorderControl != null && speak != null
            ? WakePhraseGate(now: effectiveNow)
            : WakePhraseGate.disabled());

    return VoiceCommandDispatcher._(
      resolver: resolver ?? const RuleBasedIntentResolver(),
      registry: registry,
      timerHandlers: [timerHandler],
      wakePhraseGate: effectiveWakePhraseGate,
      now: effectiveNow,
      speak: speak,
      minConfidence: minConfidence,
    );
  }

  final IntentResolver _resolver;
  final Map<VoiceIntent, VoiceCommandHandler> _registry;
  final List<TimerCommandHandler> _timerHandlers;
  final WakePhraseGate _wakePhraseGate;
  final DateTime Function() _now;
  final SpeakCallback? _speak;
  final double _minConfidence;

  final BehaviorSubject<VoiceCommandResult> _results =
      BehaviorSubject<VoiceCommandResult>();

  /// A short-lived dialogue turn: the previous command is waiting on one slot
  /// (e.g. pause duration) and the next utterance is treated as the answer.
  VoiceCommand? _pendingCommand;
  String? _pendingSlot;
  DateTime? _pendingStartedAtUtc;
  DateTime? _pendingExpiresAtUtc;

  /// How long a "for how long?"-style question stays answerable.
  static const Duration followUpWindow = Duration(seconds: 30);

  static final RegExp _bareFollowUpDurationPattern = RegExp(
    r'^(?:for\s+)?(?:'
    r'\d+\s*(?:seconds?|minutes?|hours?)'
    r'|half an? hour'
    r'|quarter of an hour'
    r'|(?:a|an|one|two|three|four|five|six|seven|eight|nine|ten|fifteen|'
    r'twenty|thirty|forty(?:[ -]five)?|fifty|sixty|ninety)\s+'
    r'(?:seconds?|minutes?|hours?)'
    r')(?:,?\s+please)?[.!?]?$',
  );

  /// True while the previous command's follow-up question ("for how long?")
  /// is still answerable. A bare answer is accepted only during this bounded
  /// window; otherwise the wake phrase is required again.
  bool get hasPendingFollowUp {
    final command = _pendingCommand;
    final slot = _pendingSlot;
    final startedAt = _pendingStartedAtUtc;
    final expiresAt = _pendingExpiresAtUtc;
    if (command == null ||
        slot == null ||
        startedAt == null ||
        expiresAt == null) {
      if (command != null ||
          slot != null ||
          startedAt != null ||
          expiresAt != null) {
        _clearPendingFollowUp();
      }
      return false;
    }

    final now = _now().toUtc();
    if (now.isBefore(startedAt) || !now.isBefore(expiresAt)) {
      // A clock rollback or expiry revokes the temporary bare-answer boundary.
      _clearPendingFollowUp();
      return false;
    }
    return true;
  }

  /// Whether ambient transcripts must pass the local wake-phrase boundary.
  bool get requiresWakePhrase => _wakePhraseGate.enabled;

  /// Stream of executed command results, for a command log / toast UI.
  ValueStream<VoiceCommandResult> get results => _results.stream;

  /// Live voice timers (across all timer handlers), for a countdown UI.
  List<VoiceTimer> get activeTimers =>
      _timerHandlers.expand((h) => h.activeTimers).toList(growable: false);

  /// Gate + parse + execute a raw transcript end-to-end. The returned executed
  /// result is also pushed onto [results] and (best-effort) spoken aloud.
  ///
  /// Ambient speech rejected by the wake gate is returned silently, is not
  /// published, and carries no transcript. When the previous result asked a
  /// follow-up question (missing slot), only a duration-only bare answer bypasses
  /// the gate while [hasPendingFollowUp] is live. Any unrelated command must use
  /// the wake phrase again and ambient chatter leaves the pending turn intact.
  Future<VoiceCommandResult> dispatch(String transcript) async {
    if (hasPendingFollowUp) {
      final answerDecision = _wakePhraseGate.evaluate(
        transcript,
        allowBareFollowUp: true,
      );
      if (answerDecision.accepted) {
        final seconds = _bareFollowUpDurationSeconds(
          answerDecision.commandText,
        );
        if (seconds != null) {
          final pending = _takePendingFollowUp();
          if (pending != null) {
            return dispatchCommand(
              pending.command.copyWith(
                slots: {...pending.command.slots, pending.slot: '$seconds'},
              ),
            );
          }
        }
      }
    }

    final gateDecision = _wakePhraseGate.evaluate(transcript);
    if (!gateDecision.accepted) {
      return VoiceCommandResult(
        command: const VoiceCommand(
          intent: VoiceIntent.unknown,
          transcript: '',
          confidence: 0,
        ),
        handled: false,
        success: false,
        spokenResponse: '',
        data: {
          'wakePhraseAccepted': false,
          if (gateDecision.rejectionReason != null)
            'wakePhraseRejection': gateDecision.rejectionReason!.name,
        },
      );
    }

    // A wake-prefixed duration is also a valid answer to the active question.
    if (hasPendingFollowUp) {
      final seconds = _bareFollowUpDurationSeconds(gateDecision.commandText);
      if (seconds != null) {
        final pending = _takePendingFollowUp();
        if (pending != null) {
          return dispatchCommand(
            pending.command.copyWith(
              slots: {...pending.command.slots, pending.slot: '$seconds'},
            ),
          );
        }
      }
    }

    // A valid new wake-phrase command supersedes an unanswered dialogue turn.
    _clearPendingFollowUp();
    final command = await _resolver.resolve(gateDecision.commandText);
    return dispatchCommand(command);
  }

  static int? _bareFollowUpDurationSeconds(String rawText) {
    final text = VoiceLimits.clip(rawText, VoiceLimits.maxTranscriptChars)
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'\s+'), ' ');
    if (!_bareFollowUpDurationPattern.hasMatch(text)) {
      return null;
    }
    return VoiceCommandParser.spokenDurationSeconds(text);
  }

  ({VoiceCommand command, String slot})? _takePendingFollowUp() {
    if (!hasPendingFollowUp) {
      return null;
    }
    final command = _pendingCommand!;
    final slot = _pendingSlot!;
    _clearPendingFollowUp();
    return (command: command, slot: slot);
  }

  void _clearPendingFollowUp() {
    _pendingCommand = null;
    _pendingSlot = null;
    _pendingStartedAtUtc = null;
    _pendingExpiresAtUtc = null;
  }

  /// Execute an already-parsed command (useful when the parser is swapped for
  /// an external NLU service upstream).
  Future<VoiceCommandResult> dispatchCommand(VoiceCommand command) async {
    final result = await _execute(command);
    if (result.data[VoiceCommandResult.followUpSlotKey] case final String slot
        when slot.isNotEmpty) {
      final now = _now().toUtc();
      _pendingCommand = result.command;
      _pendingSlot = slot;
      _pendingStartedAtUtc = now;
      _pendingExpiresAtUtc = now.add(followUpWindow);
    }
    if (!_results.isClosed) {
      _results.add(result);
    }
    final phrase = result.spokenResponse;
    if (phrase.isNotEmpty && _speak != null) {
      try {
        await _speak(phrase);
      } catch (_) {
        // TTS must never break the command pipeline.
      }
    }
    return result;
  }

  Future<VoiceCommandResult> _execute(VoiceCommand command) async {
    if (!command.isRecognized) {
      return VoiceCommandResult.unrecognized(command);
    }
    // Fail-closed comparison: `>=` is false for NaN, so a NaN/garbage
    // confidence from an untrusted resolver can never clear the gate (unlike
    // `confidence < threshold`, which NaN slips through).
    if (!(VoiceLimits.sanitizeConfidence(command.confidence) >=
        _minConfidence)) {
      return VoiceCommandResult.failure(
        command,
        'I think I misheard — could you repeat that?',
      );
    }
    final handler = _registry[command.intent];
    if (handler == null) {
      return VoiceCommandResult.notImplemented(command);
    }
    try {
      return await handler.handle(command);
    } catch (_) {
      return VoiceCommandResult.failure(
        command,
        'Something went wrong running that command.',
      );
    }
  }

  Future<void> dispose() async {
    _clearPendingFollowUp();
    for (final h in _timerHandlers) {
      h.dispose();
    }
    await _results.close();
  }
}
