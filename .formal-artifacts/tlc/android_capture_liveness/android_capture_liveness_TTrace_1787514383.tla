---- MODULE android_capture_liveness_TTrace_1787514383 ----
EXTENDS Sequences, TLCExt, Toolbox, android_capture_liveness, Naturals, TLC

_expression ==
    LET android_capture_liveness_TEExpression == INSTANCE android_capture_liveness_TEExpression
    IN android_capture_liveness_TEExpression!expression
----

_trace ==
    LET android_capture_liveness_TETrace == INSTANCE android_capture_liveness_TETrace
    IN android_capture_liveness_TETrace!trace
----

_inv ==
    ~(
        TLCGet("level") = Len(_TETrace)
        /\
        request = (FALSE)
        /\
        micDenied = (FALSE)
        /\
        recording = (FALSE)
        /\
        stall = (0)
        /\
        interrupted = (FALSE)
        /\
        latched = (TRUE)
        /\
        resumes = (0)
        /\
        intend = (TRUE)
    )
----

_init ==
    /\ interrupted = _TETrace[1].interrupted
    /\ request = _TETrace[1].request
    /\ micDenied = _TETrace[1].micDenied
    /\ recording = _TETrace[1].recording
    /\ latched = _TETrace[1].latched
    /\ resumes = _TETrace[1].resumes
    /\ stall = _TETrace[1].stall
    /\ intend = _TETrace[1].intend
----

_next ==
    /\ \E i,j \in DOMAIN _TETrace:
        /\ \/ /\ j = i + 1
              /\ i = TLCGet("level")
        /\ interrupted  = _TETrace[i].interrupted
        /\ interrupted' = _TETrace[j].interrupted
        /\ request  = _TETrace[i].request
        /\ request' = _TETrace[j].request
        /\ micDenied  = _TETrace[i].micDenied
        /\ micDenied' = _TETrace[j].micDenied
        /\ recording  = _TETrace[i].recording
        /\ recording' = _TETrace[j].recording
        /\ latched  = _TETrace[i].latched
        /\ latched' = _TETrace[j].latched
        /\ resumes  = _TETrace[i].resumes
        /\ resumes' = _TETrace[j].resumes
        /\ stall  = _TETrace[i].stall
        /\ stall' = _TETrace[j].stall
        /\ intend  = _TETrace[i].intend
        /\ intend' = _TETrace[j].intend

\* Uncomment the ASSUME below to write the states of the error trace
\* to the given file in Json format. Note that you can pass any tuple
\* to `JsonSerialize`. For example, a sub-sequence of _TETrace.
    \* ASSUME
    \*     LET J == INSTANCE Json
    \*         IN J!JsonSerialize("android_capture_liveness_TTrace_1787514383.json", _TETrace)

=============================================================================

 Note that you can extract this module `android_capture_liveness_TEExpression`
  to a dedicated file to reuse `expression` (the module in the 
  dedicated `android_capture_liveness_TEExpression.tla` file takes precedence 
  over the module `android_capture_liveness_TEExpression` below).

---- MODULE android_capture_liveness_TEExpression ----
EXTENDS Sequences, TLCExt, Toolbox, android_capture_liveness, Naturals, TLC

expression == 
    [
        \* To hide variables of the `android_capture_liveness` spec from the error trace,
        \* remove the variables below.  The trace will be written in the order
        \* of the fields of this record.
        interrupted |-> interrupted
        ,request |-> request
        ,micDenied |-> micDenied
        ,recording |-> recording
        ,latched |-> latched
        ,resumes |-> resumes
        ,stall |-> stall
        ,intend |-> intend
        
        \* Put additional constant-, state-, and action-level expressions here:
        \* ,_stateNumber |-> _TEPosition
        \* ,_interruptedUnchanged |-> interrupted = interrupted'
        
        \* Format the `interrupted` variable as Json value.
        \* ,_interruptedJson |->
        \*     LET J == INSTANCE Json
        \*     IN J!ToJson(interrupted)
        
        \* Lastly, you may build expressions over arbitrary sets of states by
        \* leveraging the _TETrace operator.  For example, this is how to
        \* count the number of times a spec variable changed up to the current
        \* state in the trace.
        \* ,_interruptedModCount |->
        \*     LET F[s \in DOMAIN _TETrace] ==
        \*         IF s = 1 THEN 0
        \*         ELSE IF _TETrace[s].interrupted # _TETrace[s-1].interrupted
        \*             THEN 1 + F[s-1] ELSE F[s-1]
        \*     IN F[_TEPosition - 1]
    ]

=============================================================================



Parsing and semantic processing can take forever if the trace below is long.
 In this case, it is advised to uncomment the module below to deserialize the
 trace from a generated binary file.

\*
\*---- MODULE android_capture_liveness_TETrace ----
\*EXTENDS IOUtils, android_capture_liveness, TLC
\*
\*trace == IODeserialize("android_capture_liveness_TTrace_1787514383.bin", TRUE)
\*
\*=============================================================================
\*

---- MODULE android_capture_liveness_TETrace ----
EXTENDS android_capture_liveness, TLC

trace == 
    <<
    ([request |-> FALSE,micDenied |-> FALSE,recording |-> TRUE,stall |-> 0,interrupted |-> FALSE,latched |-> FALSE,resumes |-> 0,intend |-> TRUE]),
    ([request |-> TRUE,micDenied |-> TRUE,recording |-> FALSE,stall |-> 0,interrupted |-> FALSE,latched |-> TRUE,resumes |-> 0,intend |-> TRUE]),
    ([request |-> FALSE,micDenied |-> TRUE,recording |-> FALSE,stall |-> 0,interrupted |-> FALSE,latched |-> TRUE,resumes |-> 1,intend |-> TRUE]),
    ([request |-> FALSE,micDenied |-> TRUE,recording |-> FALSE,stall |-> 0,interrupted |-> FALSE,latched |-> TRUE,resumes |-> 0,intend |-> TRUE]),
    ([request |-> FALSE,micDenied |-> FALSE,recording |-> FALSE,stall |-> 0,interrupted |-> FALSE,latched |-> TRUE,resumes |-> 0,intend |-> TRUE])
    >>
----


=============================================================================

---- CONFIG android_capture_liveness_TTrace_1787514383 ----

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
\* Generated on Sun Aug 23 19:46:24 UTC 2026