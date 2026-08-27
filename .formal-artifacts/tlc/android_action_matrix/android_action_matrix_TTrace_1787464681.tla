---- MODULE android_action_matrix_TTrace_1787464681 ----
EXTENDS Sequences, TLCExt, Toolbox, Naturals, TLC, android_action_matrix

_expression ==
    LET android_action_matrix_TEExpression == INSTANCE android_action_matrix_TEExpression
    IN android_action_matrix_TEExpression!expression
----

_trace ==
    LET android_action_matrix_TETrace == INSTANCE android_action_matrix_TETrace
    IN android_action_matrix_TETrace!trace
----

_inv ==
    ~(
        TLCGet("level") = Len(_TETrace)
        /\
        s = ([session |-> 0, token |-> 0, onboarded |-> FALSE, consentMic |-> FALSE, deviceRevoked |-> FALSE, screen |-> 0, disposed |-> FALSE, net |-> 1, batteryLow |-> FALSE, charging |-> FALSE, mfa |-> 0, permMic |-> 1, capture |-> 0, intendRecording |-> FALSE, fgsBelievedRunning |-> FALSE, interrupted |-> FALSE, resumePending |-> FALSE, stallTicks |-> 0, autoResumes |-> 0, foreground |-> TRUE, localSegments |-> 0, pendingUploads |-> 1, uploading |-> TRUE, drainCommitted |-> TRUE, retentionRunning |-> FALSE, indexWriters |-> 1, journalCorrupt |-> FALSE, lostRecordedAudio |-> TRUE, enumerationBricked |-> FALSE, watchdogAbsorbed |-> FALSE, captureDiedUnnoticed |-> FALSE, startedWithoutPermission |-> FALSE, startedCaptureUnauthorised |-> FALSE, drainedWhileBlocked |-> FALSE, uploadedThroughOutage |-> FALSE, recordedAfterRevocation |-> FALSE, stoppedWithLatchSet |-> FALSE])
    )
----

_init ==
    /\ s = _TETrace[1].s
----

_next ==
    /\ \E i,j \in DOMAIN _TETrace:
        /\ \/ /\ j = i + 1
              /\ i = TLCGet("level")
        /\ s  = _TETrace[i].s
        /\ s' = _TETrace[j].s

\* Uncomment the ASSUME below to write the states of the error trace
\* to the given file in Json format. Note that you can pass any tuple
\* to `JsonSerialize`. For example, a sub-sequence of _TETrace.
    \* ASSUME
    \*     LET J == INSTANCE Json
    \*         IN J!JsonSerialize("android_action_matrix_TTrace_1787464681.json", _TETrace)

=============================================================================

 Note that you can extract this module `android_action_matrix_TEExpression`
  to a dedicated file to reuse `expression` (the module in the 
  dedicated `android_action_matrix_TEExpression.tla` file takes precedence 
  over the module `android_action_matrix_TEExpression` below).

---- MODULE android_action_matrix_TEExpression ----
EXTENDS Sequences, TLCExt, Toolbox, Naturals, TLC, android_action_matrix

expression == 
    [
        \* To hide variables of the `android_action_matrix` spec from the error trace,
        \* remove the variables below.  The trace will be written in the order
        \* of the fields of this record.
        s |-> s
        
        \* Put additional constant-, state-, and action-level expressions here:
        \* ,_stateNumber |-> _TEPosition
        \* ,_sUnchanged |-> s = s'
        
        \* Format the `s` variable as Json value.
        \* ,_sJson |->
        \*     LET J == INSTANCE Json
        \*     IN J!ToJson(s)
        
        \* Lastly, you may build expressions over arbitrary sets of states by
        \* leveraging the _TETrace operator.  For example, this is how to
        \* count the number of times a spec variable changed up to the current
        \* state in the trace.
        \* ,_sModCount |->
        \*     LET F[s \in DOMAIN _TETrace] ==
        \*         IF s = 1 THEN 0
        \*         ELSE IF _TETrace[s].s # _TETrace[s-1].s
        \*             THEN 1 + F[s-1] ELSE F[s-1]
        \*     IN F[_TEPosition - 1]
    ]

=============================================================================



Parsing and semantic processing can take forever if the trace below is long.
 In this case, it is advised to uncomment the module below to deserialize the
 trace from a generated binary file.

\*
\*---- MODULE android_action_matrix_TETrace ----
\*EXTENDS IOUtils, TLC, android_action_matrix
\*
\*trace == IODeserialize("android_action_matrix_TTrace_1787464681.bin", TRUE)
\*
\*=============================================================================
\*

---- MODULE android_action_matrix_TETrace ----
EXTENDS TLC, android_action_matrix

trace == 
    <<
    ([s |-> [session |-> 0, token |-> 0, onboarded |-> FALSE, consentMic |-> FALSE, deviceRevoked |-> FALSE, screen |-> 0, disposed |-> FALSE, net |-> 1, batteryLow |-> FALSE, charging |-> FALSE, mfa |-> 0, permMic |-> 0, capture |-> 0, intendRecording |-> FALSE, fgsBelievedRunning |-> FALSE, interrupted |-> FALSE, resumePending |-> FALSE, stallTicks |-> 0, autoResumes |-> 0, foreground |-> TRUE, localSegments |-> 0, pendingUploads |-> 0, uploading |-> FALSE, drainCommitted |-> FALSE, retentionRunning |-> FALSE, indexWriters |-> 0, journalCorrupt |-> FALSE, lostRecordedAudio |-> FALSE, enumerationBricked |-> FALSE, watchdogAbsorbed |-> FALSE, captureDiedUnnoticed |-> FALSE, startedWithoutPermission |-> FALSE, startedCaptureUnauthorised |-> FALSE, drainedWhileBlocked |-> FALSE, uploadedThroughOutage |-> FALSE, recordedAfterRevocation |-> FALSE, stoppedWithLatchSet |-> FALSE]]),
    ([s |-> [session |-> 0, token |-> 0, onboarded |-> FALSE, consentMic |-> FALSE, deviceRevoked |-> FALSE, screen |-> 0, disposed |-> FALSE, net |-> 1, batteryLow |-> FALSE, charging |-> FALSE, mfa |-> 0, permMic |-> 1, capture |-> 0, intendRecording |-> FALSE, fgsBelievedRunning |-> FALSE, interrupted |-> FALSE, resumePending |-> FALSE, stallTicks |-> 0, autoResumes |-> 0, foreground |-> TRUE, localSegments |-> 0, pendingUploads |-> 0, uploading |-> FALSE, drainCommitted |-> FALSE, retentionRunning |-> FALSE, indexWriters |-> 0, journalCorrupt |-> FALSE, lostRecordedAudio |-> FALSE, enumerationBricked |-> FALSE, watchdogAbsorbed |-> FALSE, captureDiedUnnoticed |-> FALSE, startedWithoutPermission |-> FALSE, startedCaptureUnauthorised |-> FALSE, drainedWhileBlocked |-> FALSE, uploadedThroughOutage |-> FALSE, recordedAfterRevocation |-> FALSE, stoppedWithLatchSet |-> FALSE]]),
    ([s |-> [session |-> 0, token |-> 0, onboarded |-> FALSE, consentMic |-> FALSE, deviceRevoked |-> FALSE, screen |-> 0, disposed |-> FALSE, net |-> 1, batteryLow |-> FALSE, charging |-> FALSE, mfa |-> 0, permMic |-> 1, capture |-> 0, intendRecording |-> FALSE, fgsBelievedRunning |-> FALSE, interrupted |-> FALSE, resumePending |-> FALSE, stallTicks |-> 0, autoResumes |-> 0, foreground |-> TRUE, localSegments |-> 1, pendingUploads |-> 1, uploading |-> FALSE, drainCommitted |-> FALSE, retentionRunning |-> FALSE, indexWriters |-> 0, journalCorrupt |-> FALSE, lostRecordedAudio |-> FALSE, enumerationBricked |-> FALSE, watchdogAbsorbed |-> FALSE, captureDiedUnnoticed |-> FALSE, startedWithoutPermission |-> FALSE, startedCaptureUnauthorised |-> FALSE, drainedWhileBlocked |-> FALSE, uploadedThroughOutage |-> FALSE, recordedAfterRevocation |-> FALSE, stoppedWithLatchSet |-> FALSE]]),
    ([s |-> [session |-> 0, token |-> 0, onboarded |-> FALSE, consentMic |-> FALSE, deviceRevoked |-> FALSE, screen |-> 0, disposed |-> FALSE, net |-> 1, batteryLow |-> FALSE, charging |-> FALSE, mfa |-> 0, permMic |-> 1, capture |-> 0, intendRecording |-> FALSE, fgsBelievedRunning |-> FALSE, interrupted |-> FALSE, resumePending |-> FALSE, stallTicks |-> 0, autoResumes |-> 0, foreground |-> TRUE, localSegments |-> 1, pendingUploads |-> 1, uploading |-> TRUE, drainCommitted |-> FALSE, retentionRunning |-> FALSE, indexWriters |-> 0, journalCorrupt |-> FALSE, lostRecordedAudio |-> FALSE, enumerationBricked |-> FALSE, watchdogAbsorbed |-> FALSE, captureDiedUnnoticed |-> FALSE, startedWithoutPermission |-> FALSE, startedCaptureUnauthorised |-> FALSE, drainedWhileBlocked |-> FALSE, uploadedThroughOutage |-> FALSE, recordedAfterRevocation |-> FALSE, stoppedWithLatchSet |-> FALSE]]),
    ([s |-> [session |-> 0, token |-> 0, onboarded |-> FALSE, consentMic |-> FALSE, deviceRevoked |-> FALSE, screen |-> 0, disposed |-> FALSE, net |-> 1, batteryLow |-> FALSE, charging |-> FALSE, mfa |-> 0, permMic |-> 1, capture |-> 0, intendRecording |-> FALSE, fgsBelievedRunning |-> FALSE, interrupted |-> FALSE, resumePending |-> FALSE, stallTicks |-> 0, autoResumes |-> 0, foreground |-> TRUE, localSegments |-> 1, pendingUploads |-> 1, uploading |-> TRUE, drainCommitted |-> FALSE, retentionRunning |-> TRUE, indexWriters |-> 0, journalCorrupt |-> FALSE, lostRecordedAudio |-> FALSE, enumerationBricked |-> FALSE, watchdogAbsorbed |-> FALSE, captureDiedUnnoticed |-> FALSE, startedWithoutPermission |-> FALSE, startedCaptureUnauthorised |-> FALSE, drainedWhileBlocked |-> FALSE, uploadedThroughOutage |-> FALSE, recordedAfterRevocation |-> FALSE, stoppedWithLatchSet |-> FALSE]]),
    ([s |-> [session |-> 0, token |-> 0, onboarded |-> FALSE, consentMic |-> FALSE, deviceRevoked |-> FALSE, screen |-> 0, disposed |-> FALSE, net |-> 1, batteryLow |-> FALSE, charging |-> FALSE, mfa |-> 0, permMic |-> 1, capture |-> 0, intendRecording |-> FALSE, fgsBelievedRunning |-> FALSE, interrupted |-> FALSE, resumePending |-> FALSE, stallTicks |-> 0, autoResumes |-> 0, foreground |-> TRUE, localSegments |-> 1, pendingUploads |-> 1, uploading |-> TRUE, drainCommitted |-> TRUE, retentionRunning |-> TRUE, indexWriters |-> 1, journalCorrupt |-> FALSE, lostRecordedAudio |-> FALSE, enumerationBricked |-> FALSE, watchdogAbsorbed |-> FALSE, captureDiedUnnoticed |-> FALSE, startedWithoutPermission |-> FALSE, startedCaptureUnauthorised |-> FALSE, drainedWhileBlocked |-> FALSE, uploadedThroughOutage |-> FALSE, recordedAfterRevocation |-> FALSE, stoppedWithLatchSet |-> FALSE]]),
    ([s |-> [session |-> 0, token |-> 0, onboarded |-> FALSE, consentMic |-> FALSE, deviceRevoked |-> FALSE, screen |-> 0, disposed |-> FALSE, net |-> 1, batteryLow |-> FALSE, charging |-> FALSE, mfa |-> 0, permMic |-> 1, capture |-> 0, intendRecording |-> FALSE, fgsBelievedRunning |-> FALSE, interrupted |-> FALSE, resumePending |-> FALSE, stallTicks |-> 0, autoResumes |-> 0, foreground |-> TRUE, localSegments |-> 0, pendingUploads |-> 1, uploading |-> TRUE, drainCommitted |-> TRUE, retentionRunning |-> TRUE, indexWriters |-> 1, journalCorrupt |-> FALSE, lostRecordedAudio |-> FALSE, enumerationBricked |-> FALSE, watchdogAbsorbed |-> FALSE, captureDiedUnnoticed |-> FALSE, startedWithoutPermission |-> FALSE, startedCaptureUnauthorised |-> FALSE, drainedWhileBlocked |-> FALSE, uploadedThroughOutage |-> FALSE, recordedAfterRevocation |-> FALSE, stoppedWithLatchSet |-> FALSE]]),
    ([s |-> [session |-> 0, token |-> 0, onboarded |-> FALSE, consentMic |-> FALSE, deviceRevoked |-> FALSE, screen |-> 0, disposed |-> FALSE, net |-> 1, batteryLow |-> FALSE, charging |-> FALSE, mfa |-> 0, permMic |-> 1, capture |-> 0, intendRecording |-> FALSE, fgsBelievedRunning |-> FALSE, interrupted |-> FALSE, resumePending |-> FALSE, stallTicks |-> 0, autoResumes |-> 0, foreground |-> TRUE, localSegments |-> 0, pendingUploads |-> 1, uploading |-> TRUE, drainCommitted |-> TRUE, retentionRunning |-> FALSE, indexWriters |-> 1, journalCorrupt |-> FALSE, lostRecordedAudio |-> TRUE, enumerationBricked |-> FALSE, watchdogAbsorbed |-> FALSE, captureDiedUnnoticed |-> FALSE, startedWithoutPermission |-> FALSE, startedCaptureUnauthorised |-> FALSE, drainedWhileBlocked |-> FALSE, uploadedThroughOutage |-> FALSE, recordedAfterRevocation |-> FALSE, stoppedWithLatchSet |-> FALSE]])
    >>
----


=============================================================================

---- CONFIG android_action_matrix_TTrace_1787464681 ----

INVARIANT
    _inv

CHECK_DEADLOCK
    \* CHECK_DEADLOCK off because of PROPERTY or INVARIANT above.
    FALSE

INIT
    _init

NEXT
    _next

CONSTANT
    _TETrace <- _trace

ALIAS
    _expression
=============================================================================
\* Generated on Sun Aug 23 05:58:02 UTC 2026