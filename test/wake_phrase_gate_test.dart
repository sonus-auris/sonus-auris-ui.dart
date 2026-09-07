import 'package:audio_dashcam/src/services/voice/handlers/recording_command_handler.dart';
import 'package:audio_dashcam/src/services/voice/voice_command_dispatcher.dart';
import 'package:audio_dashcam/src/services/voice/voice_command_handler.dart';
import 'package:audio_dashcam/src/services/voice/wake_phrase_gate.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('WakePhraseGate', () {
    test('accepts an exact leading phrase and strips it', () {
      final gate = WakePhraseGate();

      final decision = gate.evaluate('  HEY   SONUS, set a timer for 5 minutes ');

      expect(decision.accepted, isTrue);
      expect(decision.commandText, 'set a timer for 5 minutes');
      expect(decision.rejectionReason, isNull);
    });

    test('rejects prefix collisions and ordinary ambient speech', () {
      final gate = WakePhraseGate(phrases: const ['auris']);

      final collision = gate.evaluate('auristotle, stop recording');
      final ambient = gate.evaluate('please stop recording after class');

      expect(collision.accepted, isFalse);
      expect(
        collision.rejectionReason,
        WakePhraseRejectionReason.missingWakePhrase,
      );
      expect(collision.commandText, isEmpty);
      expect(ambient.accepted, isFalse);
      expect(ambient.commandText, isEmpty);
    });

    test('rejects a wake phrase with no command', () {
      final gate = WakePhraseGate();

      final decision = gate.evaluate('Hey Sonus!');

      expect(decision.accepted, isFalse);
      expect(
        decision.rejectionReason,
        WakePhraseRejectionReason.emptyCommand,
      );
      expect(decision.commandText, isEmpty);
    });

    test('suppresses punctuation variants of an immediate replay', () {
      var now = DateTime.utc(2026, 9, 7, 12);
      final gate = WakePhraseGate(now: () => now);

      expect(gate.evaluate('hey sonus, stop recording').accepted, isTrue);
      final replay = gate.evaluate('hey auris stop recording!');

      expect(replay.accepted, isFalse);
      expect(
        replay.rejectionReason,
        WakePhraseRejectionReason.duplicateCommand,
      );

      now = now.add(const Duration(seconds: 3));
      expect(gate.evaluate('hey sonus, stop recording').accepted, isTrue);
      expect(
        gate.evaluate('hey sonus, confirm recording').accepted,
        isTrue,
        reason: 'A distinct command must not be blocked by the replay window.',
      );
    });

    test('clock rollback rejects and reanchors an immediate replay', () {
      var now = DateTime.utc(2026, 9, 7, 12);
      final gate = WakePhraseGate(now: () => now);

      expect(gate.evaluate('hey sonus, stop recording').accepted, isTrue);
      now = now.subtract(const Duration(hours: 1));

      final rollbackReplay = gate.evaluate('hey auris stop recording.');
      expect(rollbackReplay.accepted, isFalse);
      expect(
        rollbackReplay.rejectionReason,
        WakePhraseRejectionReason.duplicateCommand,
      );

      now = now.add(const Duration(seconds: 3));
      expect(
        gate.evaluate('hey sonus stop recording').accepted,
        isTrue,
        reason: 'Rollback re-anchors a bounded window instead of wedging it.',
      );
    });

    test('allows a bare response only for an established follow-up turn', () {
      final gate = WakePhraseGate();

      expect(gate.evaluate('ten minutes').accepted, isFalse);
      final followUp = gate.evaluate(
        'ten minutes',
        allowBareFollowUp: true,
      );

      expect(followUp.accepted, isTrue);
      expect(followUp.commandText, 'ten minutes');
    });

    test('disabled mode preserves direct/manual dispatcher behavior', () {
      final gate = WakePhraseGate.disabled();

      final decision = gate.evaluate('Stop recording');

      expect(gate.enabled, isFalse);
      expect(decision.accepted, isTrue);
      expect(decision.commandText, 'stop recording');
    });

    test('invalid enabled configuration fails closed', () {
      expect(
        () => WakePhraseGate(phrases: const [' ', '\n']),
        throwsArgumentError,
      );
      expect(
        () => WakePhraseGate(replayWindow: const Duration(seconds: -1)),
        throwsArgumentError,
      );
    });
  });

  group('hands-free dispatcher integration', () {
    test('silently rejects ambient recording commands before parsing', () async {
      var recording = true;
      var stopCalls = 0;
      final spoken = <String>[];
      final emitted = <VoiceCommandResult>[];
      final dispatcher = VoiceCommandDispatcher(
        recorderControl: RecorderControl(
          start: () async => recording = true,
          stop: () async {
            stopCalls += 1;
            recording = false;
          },
          isRecording: () => recording,
        ),
        speak: (phrase) async => spoken.add(phrase),
      );
      final subscription = dispatcher.results.listen(emitted.add);
      addTearDown(() async {
        await subscription.cancel();
        await dispatcher.dispose();
      });

      expect(dispatcher.requiresWakePhrase, isTrue);
      final result = await dispatcher.dispatch(
        'the lecturer said we should stop recording after class',
      );

      expect(result.success, isFalse);
      expect(result.spokenResponse, isEmpty);
      expect(result.command.transcript, isEmpty);
      expect(result.data['wakePhraseAccepted'], isFalse);
      expect(stopCalls, 0);
      expect(recording, isTrue);
      expect(spoken, isEmpty);
      expect(emitted, isEmpty);
    });

    test('executes an exact wake phrase once and suppresses replay', () async {
      var recording = true;
      var stopCalls = 0;
      final spoken = <String>[];
      final dispatcher = VoiceCommandDispatcher(
        recorderControl: RecorderControl(
          start: () async => recording = true,
          stop: () async {
            stopCalls += 1;
            recording = false;
          },
          isRecording: () => recording,
        ),
        speak: (phrase) async => spoken.add(phrase),
      );
      addTearDown(dispatcher.dispose);

      final first = await dispatcher.dispatch('Hey Sonus, stop recording');
      final replay = await dispatcher.dispatch('hey auris stop recording!');

      expect(first.success, isTrue);
      expect(stopCalls, 1);
      expect(recording, isFalse);
      expect(spoken, hasLength(1));
      expect(replay.success, isFalse);
      expect(replay.spokenResponse, isEmpty);
      expect(
        replay.data['wakePhraseRejection'],
        WakePhraseRejectionReason.duplicateCommand.name,
      );
      expect(stopCalls, 1);
    });

    test('bare follow-up accepts only a duration-only answer', () async {
      var recording = true;
      Duration? pausedFor;
      final dispatcher = VoiceCommandDispatcher(
        recorderControl: RecorderControl(
          start: () async => recording = true,
          stop: () async => recording = false,
          isRecording: () => recording,
          pauseFor: (duration) async {
            pausedFor = duration;
            recording = false;
          },
        ),
        speak: (_) async {},
      );
      addTearDown(dispatcher.dispose);

      final question = await dispatcher.dispatch(
        'hey sonus, pause recording',
      );
      expect(question.spokenResponse, contains('how long'));
      expect(dispatcher.hasPendingFollowUp, isTrue);

      final ambient = await dispatcher.dispatch('stop recording');
      expect(ambient.success, isFalse);
      expect(ambient.spokenResponse, isEmpty);
      expect(recording, isTrue);
      expect(pausedFor, isNull);
      expect(
        dispatcher.hasPendingFollowUp,
        isTrue,
        reason: 'Rejected ambient speech must not cancel the requested answer.',
      );

      final durationBearingChatter = await dispatcher.dispatch(
        'the lecturer said the break lasts ten minutes',
      );
      expect(durationBearingChatter.success, isFalse);
      expect(durationBearingChatter.spokenResponse, isEmpty);
      expect(recording, isTrue);
      expect(pausedFor, isNull);
      expect(
        dispatcher.hasPendingFollowUp,
        isTrue,
        reason: 'A duration embedded in ambient speech is not a bare answer.',
      );

      final answer = await dispatcher.dispatch('ten minutes');
      expect(answer.success, isTrue);
      expect(pausedFor, const Duration(minutes: 10));
    });

    test('wake-prefixed duration can answer the active follow-up', () async {
      var recording = true;
      Duration? pausedFor;
      final dispatcher = VoiceCommandDispatcher(
        recorderControl: RecorderControl(
          start: () async => recording = true,
          stop: () async => recording = false,
          isRecording: () => recording,
          pauseFor: (duration) async {
            pausedFor = duration;
            recording = false;
          },
        ),
        speak: (_) async {},
      );
      addTearDown(dispatcher.dispose);

      await dispatcher.dispatch('hey sonus, pause recording');
      final answer = await dispatcher.dispatch('hey auris, ten minutes please');

      expect(answer.success, isTrue);
      expect(pausedFor, const Duration(minutes: 10));
      expect(recording, isFalse);
      expect(dispatcher.hasPendingFollowUp, isFalse);
    });

    test('follow-up authority expires and fails closed on clock rollback', () async {
      var now = DateTime.utc(2026, 9, 7, 12);
      var recording = true;
      Duration? pausedFor;
      final dispatcher = VoiceCommandDispatcher(
        recorderControl: RecorderControl(
          start: () async => recording = true,
          stop: () async => recording = false,
          isRecording: () => recording,
          pauseFor: (duration) async {
            pausedFor = duration;
            recording = false;
          },
        ),
        speak: (_) async {},
        now: () => now,
      );
      addTearDown(dispatcher.dispose);

      await dispatcher.dispatch('hey sonus, pause recording');
      now = now.add(VoiceCommandDispatcher.followUpWindow);
      expect(dispatcher.hasPendingFollowUp, isFalse);

      final expired = await dispatcher.dispatch('ten minutes');
      expect(expired.success, isFalse);
      expect(pausedFor, isNull);
      expect(recording, isTrue);

      await dispatcher.dispatch('hey sonus, pause recording');
      expect(dispatcher.hasPendingFollowUp, isTrue);
      now = now.subtract(const Duration(minutes: 1));
      expect(dispatcher.hasPendingFollowUp, isFalse);

      final afterRollback = await dispatcher.dispatch('ten minutes');
      expect(afterRollback.success, isFalse);
      expect(pausedFor, isNull);
      expect(recording, isTrue);
    });

    test('manual dispatcher callers remain backwards compatible', () async {
      var recording = false;
      final dispatcher = VoiceCommandDispatcher(
        recorderControl: RecorderControl(
          start: () async => recording = true,
          stop: () async => recording = false,
          isRecording: () => recording,
        ),
      );
      addTearDown(dispatcher.dispose);

      expect(dispatcher.requiresWakePhrase, isFalse);
      final result = await dispatcher.dispatch('start recording');
      expect(result.success, isTrue);
      expect(recording, isTrue);
    });
  });
}
