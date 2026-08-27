---- MODULE playback_session_TTrace_1787521412 ----
EXTENDS playback_session, Sequences, TLCExt, Toolbox, Naturals, TLC

_expression ==
    LET playback_session_TEExpression == INSTANCE playback_session_TEExpression
    IN playback_session_TEExpression!expression
----

_trace ==
    LET playback_session_TETrace == INSTANCE playback_session_TETrace
    IN playback_session_TETrace!trace
----

_inv ==
    ~(
        TLCGet("level") = Len(_TETrace)
        /\
        phase = ("playing")
        /\
        gStaleCommit = (FALSE)
        /\
        err = (0)
        /\
        acks = ({[t |-> 2, g |-> 1]})
        /\
        gAckClearedLive = (TRUE)
        /\
        loads = ({})
        /\
        gEmptyLoadFailed = (FALSE)
        /\
        stok = (2)
        /\
        gSameReqIgnored = (FALSE)
        /\
        gHeldApplied = (FALSE)
        /\
        gen = (1)
        /\
        stoppedThrough = (0)
        /\
        gPosSuppressed = (FALSE)
        /\
        gStaleDropped = (FALSE)
        /\
        pos = (0)
        /\
        tl = ([c |-> 1, d0 |-> 2, d1 |-> 0])
        /\
        gLateInstall = (FALSE)
        /\
        gHeldDropped = (FALSE)
        /\
        pend = (-1)
        /\
        req = (2)
    )
----

_init ==
    /\ phase = _TETrace[1].phase
    /\ gPosSuppressed = _TETrace[1].gPosSuppressed
    /\ gStaleCommit = _TETrace[1].gStaleCommit
    /\ loads = _TETrace[1].loads
    /\ gStaleDropped = _TETrace[1].gStaleDropped
    /\ pos = _TETrace[1].pos
    /\ pend = _TETrace[1].pend
    /\ acks = _TETrace[1].acks
    /\ gAckClearedLive = _TETrace[1].gAckClearedLive
    /\ stok = _TETrace[1].stok
    /\ gLateInstall = _TETrace[1].gLateInstall
    /\ req = _TETrace[1].req
    /\ gSameReqIgnored = _TETrace[1].gSameReqIgnored
    /\ tl = _TETrace[1].tl
    /\ gEmptyLoadFailed = _TETrace[1].gEmptyLoadFailed
    /\ stoppedThrough = _TETrace[1].stoppedThrough
    /\ gHeldDropped = _TETrace[1].gHeldDropped
    /\ gen = _TETrace[1].gen
    /\ gHeldApplied = _TETrace[1].gHeldApplied
    /\ err = _TETrace[1].err
----

_next ==
    /\ \E i,j \in DOMAIN _TETrace:
        /\ \/ /\ j = i + 1
              /\ i = TLCGet("level")
        /\ phase  = _TETrace[i].phase
        /\ phase' = _TETrace[j].phase
        /\ gPosSuppressed  = _TETrace[i].gPosSuppressed
        /\ gPosSuppressed' = _TETrace[j].gPosSuppressed
        /\ gStaleCommit  = _TETrace[i].gStaleCommit
        /\ gStaleCommit' = _TETrace[j].gStaleCommit
        /\ loads  = _TETrace[i].loads
        /\ loads' = _TETrace[j].loads
        /\ gStaleDropped  = _TETrace[i].gStaleDropped
        /\ gStaleDropped' = _TETrace[j].gStaleDropped
        /\ pos  = _TETrace[i].pos
        /\ pos' = _TETrace[j].pos
        /\ pend  = _TETrace[i].pend
        /\ pend' = _TETrace[j].pend
        /\ acks  = _TETrace[i].acks
        /\ acks' = _TETrace[j].acks
        /\ gAckClearedLive  = _TETrace[i].gAckClearedLive
        /\ gAckClearedLive' = _TETrace[j].gAckClearedLive
        /\ stok  = _TETrace[i].stok
        /\ stok' = _TETrace[j].stok
        /\ gLateInstall  = _TETrace[i].gLateInstall
        /\ gLateInstall' = _TETrace[j].gLateInstall
        /\ req  = _TETrace[i].req
        /\ req' = _TETrace[j].req
        /\ gSameReqIgnored  = _TETrace[i].gSameReqIgnored
        /\ gSameReqIgnored' = _TETrace[j].gSameReqIgnored
        /\ tl  = _TETrace[i].tl
        /\ tl' = _TETrace[j].tl
        /\ gEmptyLoadFailed  = _TETrace[i].gEmptyLoadFailed
        /\ gEmptyLoadFailed' = _TETrace[j].gEmptyLoadFailed
        /\ stoppedThrough  = _TETrace[i].stoppedThrough
        /\ stoppedThrough' = _TETrace[j].stoppedThrough
        /\ gHeldDropped  = _TETrace[i].gHeldDropped
        /\ gHeldDropped' = _TETrace[j].gHeldDropped
        /\ gen  = _TETrace[i].gen
        /\ gen' = _TETrace[j].gen
        /\ gHeldApplied  = _TETrace[i].gHeldApplied
        /\ gHeldApplied' = _TETrace[j].gHeldApplied
        /\ err  = _TETrace[i].err
        /\ err' = _TETrace[j].err

\* Uncomment the ASSUME below to write the states of the error trace
\* to the given file in Json format. Note that you can pass any tuple
\* to `JsonSerialize`. For example, a sub-sequence of _TETrace.
    \* ASSUME
    \*     LET J == INSTANCE Json
    \*         IN J!JsonSerialize("playback_session_TTrace_1787521412.json", _TETrace)

=============================================================================

 Note that you can extract this module `playback_session_TEExpression`
  to a dedicated file to reuse `expression` (the module in the 
  dedicated `playback_session_TEExpression.tla` file takes precedence 
  over the module `playback_session_TEExpression` below).

---- MODULE playback_session_TEExpression ----
EXTENDS playback_session, Sequences, TLCExt, Toolbox, Naturals, TLC

expression == 
    [
        \* To hide variables of the `playback_session` spec from the error trace,
        \* remove the variables below.  The trace will be written in the order
        \* of the fields of this record.
        phase |-> phase
        ,gPosSuppressed |-> gPosSuppressed
        ,gStaleCommit |-> gStaleCommit
        ,loads |-> loads
        ,gStaleDropped |-> gStaleDropped
        ,pos |-> pos
        ,pend |-> pend
        ,acks |-> acks
        ,gAckClearedLive |-> gAckClearedLive
        ,stok |-> stok
        ,gLateInstall |-> gLateInstall
        ,req |-> req
        ,gSameReqIgnored |-> gSameReqIgnored
        ,tl |-> tl
        ,gEmptyLoadFailed |-> gEmptyLoadFailed
        ,stoppedThrough |-> stoppedThrough
        ,gHeldDropped |-> gHeldDropped
        ,gen |-> gen
        ,gHeldApplied |-> gHeldApplied
        ,err |-> err
        
        \* Put additional constant-, state-, and action-level expressions here:
        \* ,_stateNumber |-> _TEPosition
        \* ,_phaseUnchanged |-> phase = phase'
        
        \* Format the `phase` variable as Json value.
        \* ,_phaseJson |->
        \*     LET J == INSTANCE Json
        \*     IN J!ToJson(phase)
        
        \* Lastly, you may build expressions over arbitrary sets of states by
        \* leveraging the _TETrace operator.  For example, this is how to
        \* count the number of times a spec variable changed up to the current
        \* state in the trace.
        \* ,_phaseModCount |->
        \*     LET F[s \in DOMAIN _TETrace] ==
        \*         IF s = 1 THEN 0
        \*         ELSE IF _TETrace[s].phase # _TETrace[s-1].phase
        \*             THEN 1 + F[s-1] ELSE F[s-1]
        \*     IN F[_TEPosition - 1]
    ]

=============================================================================



Parsing and semantic processing can take forever if the trace below is long.
 In this case, it is advised to uncomment the module below to deserialize the
 trace from a generated binary file.

\*
\*---- MODULE playback_session_TETrace ----
\*EXTENDS playback_session, IOUtils, TLC
\*
\*trace == IODeserialize("playback_session_TTrace_1787521412.bin", TRUE)
\*
\*=============================================================================
\*

---- MODULE playback_session_TETrace ----
EXTENDS playback_session, TLC

trace == 
    <<
    ([phase |-> "idle",gStaleCommit |-> FALSE,err |-> 0,acks |-> {},gAckClearedLive |-> FALSE,loads |-> {},gEmptyLoadFailed |-> FALSE,stok |-> 0,gSameReqIgnored |-> FALSE,gHeldApplied |-> FALSE,gen |-> 0,stoppedThrough |-> 0,gPosSuppressed |-> FALSE,gStaleDropped |-> FALSE,pos |-> 0,tl |-> [c |-> 0, d0 |-> 0, d1 |-> 0],gLateInstall |-> FALSE,gHeldDropped |-> FALSE,pend |-> -1,req |-> 0]),
    ([phase |-> "loading",gStaleCommit |-> FALSE,err |-> 0,acks |-> {},gAckClearedLive |-> FALSE,loads |-> {1},gEmptyLoadFailed |-> FALSE,stok |-> 0,gSameReqIgnored |-> FALSE,gHeldApplied |-> FALSE,gen |-> 1,stoppedThrough |-> 0,gPosSuppressed |-> FALSE,gStaleDropped |-> FALSE,pos |-> 0,tl |-> [c |-> 0, d0 |-> 0, d1 |-> 0],gLateInstall |-> FALSE,gHeldDropped |-> FALSE,pend |-> -1,req |-> 2]),
    ([phase |-> "playing",gStaleCommit |-> FALSE,err |-> 0,acks |-> {},gAckClearedLive |-> FALSE,loads |-> {},gEmptyLoadFailed |-> FALSE,stok |-> 0,gSameReqIgnored |-> FALSE,gHeldApplied |-> FALSE,gen |-> 1,stoppedThrough |-> 0,gPosSuppressed |-> FALSE,gStaleDropped |-> FALSE,pos |-> 0,tl |-> [c |-> 1, d0 |-> 2, d1 |-> 0],gLateInstall |-> FALSE,gHeldDropped |-> FALSE,pend |-> -1,req |-> 2]),
    ([phase |-> "playing",gStaleCommit |-> FALSE,err |-> 0,acks |-> {[t |-> 1, g |-> 1]},gAckClearedLive |-> FALSE,loads |-> {},gEmptyLoadFailed |-> FALSE,stok |-> 1,gSameReqIgnored |-> FALSE,gHeldApplied |-> FALSE,gen |-> 1,stoppedThrough |-> 0,gPosSuppressed |-> FALSE,gStaleDropped |-> FALSE,pos |-> 0,tl |-> [c |-> 1, d0 |-> 2, d1 |-> 0],gLateInstall |-> FALSE,gHeldDropped |-> FALSE,pend |-> 0,req |-> 2]),
    ([phase |-> "playing",gStaleCommit |-> FALSE,err |-> 0,acks |-> {[t |-> 1, g |-> 1], [t |-> 2, g |-> 1]},gAckClearedLive |-> FALSE,loads |-> {},gEmptyLoadFailed |-> FALSE,stok |-> 2,gSameReqIgnored |-> FALSE,gHeldApplied |-> FALSE,gen |-> 1,stoppedThrough |-> 0,gPosSuppressed |-> FALSE,gStaleDropped |-> FALSE,pos |-> 0,tl |-> [c |-> 1, d0 |-> 2, d1 |-> 0],gLateInstall |-> FALSE,gHeldDropped |-> FALSE,pend |-> 0,req |-> 2]),
    ([phase |-> "playing",gStaleCommit |-> FALSE,err |-> 0,acks |-> {[t |-> 2, g |-> 1]},gAckClearedLive |-> TRUE,loads |-> {},gEmptyLoadFailed |-> FALSE,stok |-> 2,gSameReqIgnored |-> FALSE,gHeldApplied |-> FALSE,gen |-> 1,stoppedThrough |-> 0,gPosSuppressed |-> FALSE,gStaleDropped |-> FALSE,pos |-> 0,tl |-> [c |-> 1, d0 |-> 2, d1 |-> 0],gLateInstall |-> FALSE,gHeldDropped |-> FALSE,pend |-> -1,req |-> 2])
    >>
----


=============================================================================

---- CONFIG playback_session_TTrace_1787521412 ----
CONSTANTS
    GenerationGuard = TRUE
    StopBumpsGeneration = TRUE
    LoadPhaseGuard = TRUE
    EmptyLoadGuard = TRUE
    SeekTokenGuard = FALSE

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
\* Generated on Sun Aug 23 21:43:33 UTC 2026