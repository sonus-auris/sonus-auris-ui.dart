------------------------- MODULE playback_session -------------------------
\*
\* One playback session as a state machine: request -> asynchronous playlist
\* load -> play / pause / seek / stop, with the user free to tap another row,
\* drag the scrubber or stop while a load is still in flight.
\*
\* WHY THIS EXISTS. formal/playback_session.qnt models the same machine and
\* says so in its own header: "this model has never been typechecked, run,
\* tested or verified", because Quint needs an npm registry this environment
\* cannot reach. This module is a hand-written TLA+ transcription so the
\* machine can be checked by the pinned TLC jar, which needs only java. It is
\* NOT a translation of the .qnt file; both were written from the Dart, so
\* agreement between them is evidence, and disagreement is a question.
\*
\* Source of truth: lib/src/services/playback_session_policy.dart (489 lines)
\*                  lib/src/services/playback_timeline.dart
\*
\* DRIFT NOTICE. The .qnt model records two live defects, DEFECT 1
\* (`loadSucceeded` installs `playing` over an empty timeline) and DEFECT 2
\* (a seek acknowledgement carries only a generation, so the first ack of a
\* scrubber drag clears a latch a later seek still needs). Both are GUARDED in
\* the Dart as it stands today -- policy:295 `if (timeline.isEmpty) return
\* loadFailed(...)` and policy:404 `token != state.seekToken`. Every line
\* reference in the .qnt is 20-40 lines short of its target for the same
\* reason. So both are carried here as SAFETY invariants that must hold, each
\* with a switch that mechanically reintroduces the defect (VACUITY.md): a
\* fixed defect whose refutation cannot be reproduced on demand is
\* indistinguishable from a defect that was never modelled.
\*
\* Bounds are modelling choices, not claims. They are named and justified at
\* each definition. TLC is exhaustive WITHIN them and says nothing outside.
\*
EXTENDS Integers, FiniteSets

\*---------------------------------------------------------------------------
\* Switches. Each is TRUE for the shipped Dart. Flipping one in a .cfg
\* reintroduces exactly one removed guard, and the invariant that guard
\* protects must then be refuted. That is what makes the invariant non-vacuous.
\*---------------------------------------------------------------------------
CONSTANTS
    GenerationGuard,      \* the `generation != state.generation` early returns
    StopBumpsGeneration,  \* `stop` allocating a fresh generation (policy:417)
    LoadPhaseGuard,       \* the `state.phase != loading` half of the load guards
    EmptyLoadGuard,       \* policy:295 `if (timeline.isEmpty) -> loadFailed`
    SeekTokenGuard        \* policy:404 `token != state.seekToken`

\*---------------------------------------------------------------------------
\* Bounds
\*---------------------------------------------------------------------------

\* Three generations express issue -> supersede -> stop, the longest ordering
\* the stale-drop class needs: a generation and two successors.
MaxGen == 3

\* Two seek tokens is the smallest number that can express an acknowledgement
\* for a superseded seek arriving while a newer seek is still outstanding --
\* which is precisely the shape DEFECT 2 is about.
MaxTok == 2

\* Probe positions. 5 is past the largest representable total (3), so the
\* clamp in `PlaybackTimeline.locate` is exercised rather than assumed.
MaxProbe == 5
Probe == 0..MaxProbe

\* Two playlist ids: one to re-request (the no-op branch) and one to supersede
\* with. `describesSamePlaylistAs` is projected onto equality of the id.
NoRequest == 0
Playlists == {1, 2}

NoPending == -1        \* encodes `Duration? pendingSeek == null`
ErrNone == 0
ErrLoad == 1

\*---------------------------------------------------------------------------
\* Timelines. A stitched playlist projected to at most two entries;
\* `c` is the entry count, `d0`/`d1` the entry durations, so start(0) = 0,
\* start(1) = d0 and total = d0 + d1 (playback_timeline.dart:249-265).
\*---------------------------------------------------------------------------
EmptyTL        == [c |-> 0, d0 |-> 0, d1 |-> 0]
TLSingle       == [c |-> 1, d0 |-> 2, d1 |-> 0]
TLPair         == [c |-> 2, d0 |-> 1, d1 |-> 2]
\* A LEADING ZERO-LENGTH entry: `locate` must skip it, which is the
\* tie-resolves-to-the-later-index rule at playback_timeline.dart:108-109.
TLLeadingZero  == [c |-> 2, d0 |-> 0, d1 |-> 2]

NonEmptyTimelines == {TLSingle, TLPair, TLLeadingZero}
Timelines == NonEmptyTimelines \union {EmptyTL}
MaxTotal == 3

Clamp(v, lo, hi) == IF v < lo THEN lo ELSE IF v > hi THEN hi ELSE v

TLIsEmpty(t) == t.c = 0
TLTotal(t)   == IF t.c = 0 THEN 0 ELSE IF t.c = 1 THEN t.d0 ELSE t.d0 + t.d1
TLStart(t, i) == IF i <= 0 THEN 0 ELSE t.d0
TLDur(t, i)   == IF i <= 0 THEN t.d0 ELSE t.d1

\* The binary search at playback_timeline.dart:110-121: the greatest index
\* whose start is <= the clamped position, ties resolving to the LATER index.
TLIndex(t, p) ==
    IF t.c < 2 THEN 0
    ELSE IF t.d0 <= Clamp(p, 0, TLTotal(t)) THEN 1 ELSE 0

TLOffset(t, p) ==
    Clamp(Clamp(p, 0, TLTotal(t)) - TLStart(t, TLIndex(t, p)),
          0, TLDur(t, TLIndex(t, p)))

\* `PlaybackTimeline.positionOf` (:133-143).
TLPositionOf(t, i, o) ==
    IF i < 0 \/ i >= t.c THEN 0
    ELSE Clamp(TLStart(t, i) + Clamp(o, 0, TLDur(t, i)), 0, TLTotal(t))

\* What `seek` and `positionReported` both compute: locate, then positionOf.
\* Never applied to an empty timeline: there `locate` returns null and every
\* caller early-returns, so each use below is guarded by ~TLIsEmpty.
TLResolve(t, p) == TLPositionOf(t, TLIndex(t, p), TLOffset(t, p))

\*---------------------------------------------------------------------------
\* State
\*---------------------------------------------------------------------------
Phases == {"idle", "loading", "playing", "paused", "failed"}
IsLoaded(p) == p \in {"playing", "paused"}     \* PlaybackSessionState.isLoaded

\* An outstanding SeekEffect, identified the way the Dart identifies it:
\* by the generation it was issued under AND the seek token within it.
Acks == [g: 1..MaxGen, t: 1..MaxTok]

VARIABLES
    phase, gen, tl, pos, req, pend, stok, err, acks, loads, stoppedThrough

\* Ghosts. Every one is MONOTONE: it records that something happened so a
\* witness can name it, and nothing ever clears one. They are projected out of
\* the VIEW so they cannot multiply the state graph.
\*
\* Each is written by exactly one operator, `Ghosts` below, which takes a flag
\* per ghost and or-s it in. Hand-written `UNCHANGED <<...>>` lists were the
\* first version and they are a trap: omitting one ghost from one list makes
\* that action's successor unconstrained in that variable, which silently
\* doubles the graph and can manufacture a witness that nothing really reaches.
VARIABLES
    gStaleDropped,      \* a result from a superseded generation was discarded
    gStaleCommit,       \* a result from a superseded generation was APPLIED
    gHeldApplied,       \* a seek held across a load was applied on arrival
    gHeldDropped,       \* a seek held across a load was discarded with it
    gPosSuppressed,     \* an engine position was ignored behind a live seek
    gSameReqIgnored,    \* re-requesting the loaded playlist did not reload
    gEmptyLoadFailed,   \* an empty successful load was turned into a failure
    gAckClearedLive,    \* DEFECT 2: an ack cleared a latch a newer seek needs
    gLateInstall        \* a load installed itself after the stop that voided it

core   == <<phase, gen, tl, pos, req, pend, stok, err, acks, loads,
            stoppedThrough>>
ghosts == <<gStaleDropped, gStaleCommit, gHeldApplied, gHeldDropped,
            gPosSuppressed, gSameReqIgnored, gEmptyLoadFailed,
            gAckClearedLive, gLateInstall>>
vars   == <<core, ghosts>>

\* TLC dedups on this. The ghosts are monotone and never gate a transition, so
\* projecting them out cannot hide a reachable CORE state -- but it CAN hide a
\* state that differs from a seen one only in a ghost, which is why the
\* witnesses below run in a second pass with no VIEW. See formal/VACUITY.md.
Core == core

\* The single writer for every ghost. Pass TRUE for the ones this step sets.
Ghosts(staleDrop, staleCommit, heldApplied, heldDropped, posSuppressed,
       sameReq, emptyFailed, ackLive, lateInstall) ==
    /\ gStaleDropped'    = (gStaleDropped    \/ staleDrop)
    /\ gStaleCommit'     = (gStaleCommit     \/ staleCommit)
    /\ gHeldApplied'     = (gHeldApplied     \/ heldApplied)
    /\ gHeldDropped'     = (gHeldDropped     \/ heldDropped)
    /\ gPosSuppressed'   = (gPosSuppressed   \/ posSuppressed)
    /\ gSameReqIgnored'  = (gSameReqIgnored  \/ sameReq)
    /\ gEmptyLoadFailed' = (gEmptyLoadFailed \/ emptyFailed)
    /\ gAckClearedLive'  = (gAckClearedLive  \/ ackLive)
    /\ gLateInstall'     = (gLateInstall     \/ lateInstall)

NoGhosts == Ghosts(FALSE, FALSE, FALSE, FALSE, FALSE, FALSE, FALSE, FALSE, FALSE)

\*---------------------------------------------------------------------------
\* Init -- `PlaybackSessionState.idle()` (policy:157-166)
\*---------------------------------------------------------------------------
Init ==
    /\ phase = "idle"
    /\ gen = 0
    /\ tl = EmptyTL
    /\ pos = 0
    /\ req = NoRequest
    /\ pend = NoPending
    /\ stok = 0
    /\ err = ErrNone
    /\ acks = {}
    /\ loads = {}
    /\ stoppedThrough = 0
    /\ gStaleDropped = FALSE
    /\ gStaleCommit = FALSE
    /\ gHeldApplied = FALSE
    /\ gHeldDropped = FALSE
    /\ gPosSuppressed = FALSE
    /\ gSameReqIgnored = FALSE
    /\ gEmptyLoadFailed = FALSE
    /\ gAckClearedLive = FALSE
    /\ gLateInstall = FALSE

\* A seek is HELD (as opposed to acknowledged) exactly while loading: that is
\* the branch at policy:365-372 which stores a target and issues no effect.
HeldSeek == phase = "loading" /\ pend # NoPending

\*---------------------------------------------------------------------------
\* Transitions. One action per production construct, named after it.
\*
\* A transition the policy refuses by returning the state unchanged is a
\* DISABLED action here. The refusals that carry a ghost -- the stale drops,
\* the same-playlist re-request, the suppressed position report -- are ENABLED
\* actions instead, because a witness has to be able to fire on them.
\*
\* Every guard the switches control is written as `Switch => condition`, so
\* turning a switch off REMOVES the check and lets the transition commit. A
\* switch that only gated a rejection path would be no mutation at all: the
\* first draft of this module made exactly that mistake with GenerationGuard,
\* and its negation test passed while proving nothing.
\*---------------------------------------------------------------------------

\* `PlaybackSessionPolicy.request` (policy:255-274), the branch that rebuilds.
\* The generation is allocated BEFORE the load is issued, which is what lets a
\* later result identify itself as stale.
RequestNew(p) ==
    /\ gen < MaxGen
    /\ ~(IsLoaded(phase) /\ req = p)
    /\ phase' = "loading"
    /\ gen' = gen + 1
    /\ tl' = EmptyTL
    /\ pos' = 0
    /\ req' = p
    /\ pend' = NoPending
    /\ err' = ErrNone
    \* copyWith: the seek token survives a request; only `stop` resets it.
    /\ stok' = stok
    \* Acknowledgements outstanding under the old generation still ARRIVE; they
    \* are dropped on arrival by the generation check, not cancelled here.
    /\ acks' = acks
    /\ loads' = loads \union {gen + 1}
    /\ UNCHANGED stoppedThrough
    /\ Ghosts(FALSE, FALSE, FALSE, HeldSeek, FALSE, FALSE, FALSE, FALSE, FALSE)

\* The early return at policy:259-261. Tapping the row that is already playing
\* does not restart it. Gated on isLoaded, so re-requesting a playlist that is
\* still LOADING does supersede it.
RequestSameIgnored(p) ==
    /\ IsLoaded(phase)
    /\ req = p
    /\ UNCHANGED core
    /\ Ghosts(FALSE, FALSE, FALSE, FALSE, FALSE, TRUE, FALSE, FALSE, FALSE)

\* The two early-return conditions shared by `loadSucceeded` (policy:283-286)
\* and `loadFailed` (policy:338-341). With both switches on this is exactly
\* `g = gen /\ phase = "loading"`.
LoadAccepted(g) ==
    /\ (GenerationGuard => g = gen)
    /\ (LoadPhaseGuard  => phase = "loading")

LoadIsLive(g) == g \in loads /\ LoadAccepted(g)

\* True when applying THIS load would be applying a superseded result.
StaleNow(g) == g # gen
\* True when THIS load was issued under a generation a stop has since voided.
VoidedByStop(g) == g <= stoppedThrough

\* `loadSucceeded` (policy:277-330) with nothing held: position zero, playing.
LoadSucceededNoSeek(g, t) ==
    /\ LoadIsLive(g)
    /\ ~TLIsEmpty(t)
    /\ pend = NoPending
    /\ phase' = "playing"
    /\ tl' = t
    /\ pos' = 0
    /\ err' = ErrNone
    /\ loads' = loads \ {g}
    /\ UNCHANGED <<gen, req, pend, stok, acks, stoppedThrough>>
    /\ Ghosts(FALSE, StaleNow(g), FALSE, FALSE, FALSE, FALSE, FALSE, FALSE,
              VoidedByStop(g))

\* `loadSucceeded` (policy:304-316) with a seek held across the load. The user
\* dragged the scrubber while it was loading and lands where they let go: the
\* held target is located in the NEW timeline, a fresh token is allocated and
\* a SeekEffect is issued, so `pendingSeek` becomes an outstanding ack rather
\* than a held target.
LoadSucceededHeldSeek(g, t) ==
    /\ LoadIsLive(g)
    /\ ~TLIsEmpty(t)
    /\ pend # NoPending
    /\ stok < MaxTok
    /\ phase' = "playing"
    /\ tl' = t
    /\ pos' = TLResolve(t, pend)
    \* policy:313 -- the latch holds the RESOLVED position, the same
    \* representation `seek` stores. (The .qnt records an asymmetry here
    \* between the raw and resolved value; the Dart no longer has one.)
    /\ pend' = TLResolve(t, pend)
    /\ stok' = stok + 1
    /\ acks' = acks \union {[g |-> gen, t |-> stok + 1]}
    /\ err' = ErrNone
    /\ loads' = loads \ {g}
    /\ UNCHANGED <<gen, req, stoppedThrough>>
    /\ Ghosts(FALSE, StaleNow(g), TRUE, FALSE, FALSE, FALSE, FALSE, FALSE,
              VoidedByStop(g))

\* policy:295-297. A SUCCESSFUL load of an empty playlist is a failure, not a
\* success: `PlaybackTimeline.forRange` returns empty whenever every candidate
\* segment clips to nothing, so this is reachable input. Without the guard the
\* session lands in `playing` over a zero-length timeline and becomes a trap --
\* `locate` returns null, so every seek and every reported position is
\* discarded while the transport says it is playing.
LoadSucceededEmpty(g) ==
    /\ EmptyLoadGuard
    /\ LoadIsLive(g)
    /\ phase' = "failed"
    /\ tl' = EmptyTL
    /\ pos' = 0
    /\ pend' = NoPending
    /\ err' = ErrLoad
    /\ loads' = loads \ {g}
    /\ UNCHANGED <<gen, req, stok, acks, stoppedThrough>>
    /\ Ghosts(FALSE, StaleNow(g), FALSE, HeldSeek, FALSE, FALSE, TRUE, FALSE,
              VoidedByStop(g))

\* MUTANT of the above: the empty-timeline guard removed, which is the shape
\* the .qnt still records as DEFECT 1. Refutes LoadedHasATimeline.
LoadSucceededEmptyUnguarded(g) ==
    /\ ~EmptyLoadGuard
    /\ LoadIsLive(g)
    /\ phase' = "playing"
    /\ tl' = EmptyTL
    /\ pos' = 0
    /\ pend' = NoPending
    /\ err' = ErrNone
    /\ loads' = loads \ {g}
    /\ UNCHANGED <<gen, req, stok, acks, stoppedThrough>>
    /\ Ghosts(FALSE, StaleNow(g), FALSE, HeldSeek, FALSE, FALSE, FALSE, FALSE,
              VoidedByStop(g))

\* `loadFailed` (policy:333-348).
LoadFailed(g) ==
    /\ LoadIsLive(g)
    /\ phase' = "failed"
    /\ tl' = EmptyTL
    /\ pos' = 0
    /\ pend' = NoPending
    /\ err' = ErrLoad
    /\ loads' = loads \ {g}
    /\ UNCHANGED <<gen, req, stok, acks, stoppedThrough>>
    /\ Ghosts(FALSE, StaleNow(g), FALSE, HeldSeek, FALSE, FALSE, FALSE, FALSE,
              VoidedByStop(g))

\* The early returns at policy:283-286 and :338-341: a result the guards
\* refuse. It changes nothing except that the load is no longer in flight.
LoadResultDropped(g) ==
    /\ g \in loads
    /\ ~LoadAccepted(g)
    /\ loads' = loads \ {g}
    /\ UNCHANGED <<phase, gen, tl, pos, req, pend, stok, err, acks,
                   stoppedThrough>>
    /\ Ghosts(TRUE, FALSE, FALSE, FALSE, FALSE, FALSE, FALSE, FALSE, FALSE)

\* `seek` while loading (policy:365-372). The target is HELD, deliberately
\* without an effect: there is no playlist to seek in yet. Holding it is what
\* makes this different from dropping the gesture, and it is why `pendingSeek`
\* can be set with no acknowledgement outstanding.
SeekHeldWhileLoading(p) ==
    /\ phase = "loading"
    /\ pend' = p
    /\ UNCHANGED <<phase, gen, tl, pos, req, stok, err, acks, loads,
                   stoppedThrough>>
    /\ NoGhosts

\* `seek` on a loaded session (policy:374-388). Sets position AND the latch to
\* the resolved target under a fresh token, so the scrubber moves at once and
\* engine positions are ignored until the acknowledgement lands.
SeekOnLoaded(p) ==
    /\ IsLoaded(phase)
    /\ ~TLIsEmpty(tl)
    /\ stok < MaxTok
    /\ pos' = TLResolve(tl, p)
    /\ pend' = TLResolve(tl, p)
    /\ stok' = stok + 1
    /\ acks' = acks \union {[g |-> gen, t |-> stok + 1]}
    /\ UNCHANGED <<phase, gen, tl, req, err, loads, stoppedThrough>>
    /\ NoGhosts

\* `seekApplied` (policy:394-414). Acknowledgement only: it clears the latch,
\* which re-opens `positionReported`. The TOKEN check is what makes a scrubber
\* drag safe -- a drag issues many seeks under ONE generation, so a
\* generation-only check would let the first acknowledgement clear a latch the
\* last seek still needs, and the thumb would snap back under the finger.
SeekApplied(a) ==
    LET matches == /\ (GenerationGuard => a.g = gen)
                   /\ (SeekTokenGuard  => a.t = stok)
                   /\ pend # NoPending
        newer    == \E b \in acks : b.g = a.g /\ b.t > a.t
    IN  /\ a \in acks
        /\ acks' = acks \ {a}
        /\ pend' = IF matches THEN NoPending ELSE pend
        /\ UNCHANGED <<phase, gen, tl, pos, req, stok, err, loads,
                       stoppedThrough>>
        /\ Ghosts(~matches, matches /\ a.g # gen, FALSE, FALSE, FALSE, FALSE,
                  FALSE, matches /\ newer, FALSE)

\* `positionReported` (policy:419-432), the branch that lands.
PositionReported(g, p) ==
    /\ (GenerationGuard => g = gen)
    /\ g >= 1
    /\ IsLoaded(phase)
    /\ pend = NoPending
    /\ ~TLIsEmpty(tl)
    /\ TLResolve(tl, p) # pos
    /\ pos' = TLResolve(tl, p)
    /\ UNCHANGED <<phase, gen, tl, req, pend, stok, err, acks, loads,
                   stoppedThrough>>
    /\ Ghosts(FALSE, g # gen, FALSE, FALSE, FALSE, FALSE, FALSE, FALSE, FALSE)

\* The `state.pendingSeek != null` half of the guard at policy:424. The engine
\* is still reporting the pre-seek position; applying it would snap the
\* scrubber backwards under the user's finger.
PositionReportSuppressed ==
    /\ IsLoaded(phase)
    /\ pend # NoPending
    /\ UNCHANGED core
    /\ Ghosts(FALSE, FALSE, FALSE, FALSE, TRUE, FALSE, FALSE, FALSE, FALSE)

\* The `generation != state.generation` half of the guard at policy:423.
PositionReportStale(g) ==
    /\ GenerationGuard
    /\ g >= 1
    /\ g < gen
    /\ UNCHANGED core
    /\ Ghosts(TRUE, FALSE, FALSE, FALSE, FALSE, FALSE, FALSE, FALSE, FALSE)

\* `play` (policy:436-444) and `pause` (policy:446-454).
Play ==
    /\ phase = "paused"
    /\ phase' = "playing"
    /\ UNCHANGED <<gen, tl, pos, req, pend, stok, err, acks, loads,
                   stoppedThrough>>
    /\ NoGhosts

Pause ==
    /\ phase = "playing"
    /\ phase' = "paused"
    /\ UNCHANGED <<gen, tl, pos, req, pend, stok, err, acks, loads,
                   stoppedThrough>>
    /\ NoGhosts

\* `transportChanged` (policy:474-487): the engine started or stopped
\* advancing on its own -- an interruption, the end of the playlist, a route
\* change. In STATE these coincide with play/pause; they differ only in
\* effects. Both are named so an adapter has a word for the distinction.
TransportChanged(playing) ==
    /\ IsLoaded(phase)
    /\ phase' = IF playing THEN "playing" ELSE "paused"
    /\ phase' # phase
    /\ UNCHANGED <<gen, tl, pos, req, pend, stok, err, acks, loads,
                   stoppedThrough>>
    /\ NoGhosts

\* `stop` (policy:458-471). Allocates a fresh generation so a load still in
\* flight cannot install itself afterwards, and REBUILDS the state rather than
\* copying it -- so request, error and the seek token are cleared too.
Stop ==
    /\ phase # "idle"
    /\ gen < MaxGen
    /\ phase' = "idle"
    /\ gen' = IF StopBumpsGeneration THEN gen + 1 ELSE gen
    /\ tl' = EmptyTL
    /\ pos' = 0
    /\ req' = NoRequest
    /\ pend' = NoPending
    /\ stok' = 0
    /\ err' = ErrNone
    /\ acks' = acks
    /\ UNCHANGED loads
    /\ stoppedThrough' = gen
    /\ Ghosts(FALSE, FALSE, FALSE, HeldSeek, FALSE, FALSE, FALSE, FALSE, FALSE)

Next ==
    \/ \E p \in Playlists : RequestNew(p)
    \/ \E p \in Playlists : RequestSameIgnored(p)
    \/ \E g \in 1..MaxGen, t \in NonEmptyTimelines : LoadSucceededNoSeek(g, t)
    \/ \E g \in 1..MaxGen, t \in NonEmptyTimelines : LoadSucceededHeldSeek(g, t)
    \/ \E g \in 1..MaxGen : LoadSucceededEmpty(g)
    \/ \E g \in 1..MaxGen : LoadSucceededEmptyUnguarded(g)
    \/ \E g \in 1..MaxGen : LoadFailed(g)
    \/ \E g \in 1..MaxGen : LoadResultDropped(g)
    \/ \E p \in Probe : SeekHeldWhileLoading(p)
    \/ \E p \in Probe : SeekOnLoaded(p)
    \/ \E a \in Acks : SeekApplied(a)
    \/ \E g \in 1..MaxGen, p \in Probe : PositionReported(g, p)
    \/ PositionReportSuppressed
    \/ \E g \in 1..MaxGen : PositionReportStale(g)
    \/ Play
    \/ Pause
    \/ \E b \in BOOLEAN : TransportChanged(b)
    \/ Stop

Spec == Init /\ [][Next]_vars

\*---------------------------------------------------------------------------
\* Safety
\*---------------------------------------------------------------------------

TypeOK ==
    /\ phase \in Phases
    /\ gen \in 0..MaxGen
    /\ tl \in Timelines
    /\ pos \in 0..MaxTotal
    /\ req \in {NoRequest} \union Playlists
    /\ pend \in {NoPending} \union Probe
    /\ stok \in 0..MaxTok
    /\ err \in {ErrNone, ErrLoad}
    /\ acks \subseteq Acks
    /\ loads \subseteq (1..MaxGen)
    /\ stoppedThrough \in 0..MaxGen

\* The stitched position is never outside the timeline it indexes.
PositionWithinTimeline == pos >= 0 /\ pos <= TLTotal(tl)

\* Idle is genuinely torn down: no playlist, no target, no error, no request.
\* Without this, `stop` could leave a scrubber pointing at nothing.
IdleIsQuiescent ==
    (phase = "idle") =>
        /\ TLIsEmpty(tl)
        /\ pos = 0
        /\ pend = NoPending
        /\ req = NoRequest
        /\ err = ErrNone
        /\ stok = 0

\* A failed session can always say why. The UI has no other source for it.
FailedHasAReason ==
    /\ (phase = "failed") => err = ErrLoad
    /\ (err = ErrLoad) => phase = "failed"

\* Promoted from the .qnt's DEFECT 1, which the Dart now guards at policy:295.
\* A loaded session ALWAYS has something to play. Its negation is the trap:
\* transport says playing, `locate` returns null, every gesture is discarded.
LoadedHasATimeline == IsLoaded(phase) => ~TLIsEmpty(tl)

\* Promoted from the .qnt's DEFECT 2, which the Dart now guards at policy:404.
\* An acknowledgement never clears a latch that a NEWER seek under the same
\* generation is still relying on -- the scrubber snap-back.
SeekAckMatchesItsSeek == ~gAckClearedLive

\* A load never installs itself after the stop that voided it.
StopPreventsLateInstall == ~gLateInstall

\* Nothing issued under a superseded generation is ever APPLIED. This is the
\* property the whole generation discipline exists for, and the one the leaked
\* presence socket in rust_device_presence_client.dart lacked.
NoStaleResultCommits == ~gStaleCommit

\* At most one load is live at a time: everything older has been superseded,
\* and a superseded load's generation is strictly below the current one.
SingleFlightLoad ==
    /\ Cardinality({g \in loads : g = gen}) <= 1
    /\ \A g \in loads : g <= gen

\* A held seek is only ever held while the load it is waiting for is in
\* flight. If it outlived its load it would be applied to a later playlist.
HeldSeekBelongsToItsLoad ==
    (phase = "loading" /\ pend # NoPending) => gen \in loads

\* The latch is only set on a session that has something to seek in, or one
\* that is still loading and therefore holding the target.
LatchImpliesSeekable ==
    (pend # NoPending) =>
        (phase = "loading" \/ (IsLoaded(phase) /\ ~TLIsEmpty(tl)))

\* `locate` returns a cursor for EVERY position on EVERY non-empty timeline.
\* This is why the `cursor == null` branch inside loadSucceeded's held-seek
\* handling is unreachable, and it is checked rather than assumed.
TimelineMappingIsTotal ==
    \A t \in NonEmptyTimelines, p \in Probe :
        /\ TLIndex(t, p) >= 0
        /\ TLIndex(t, p) < t.c
        /\ TLOffset(t, p) >= 0
        /\ TLOffset(t, p) <= TLDur(t, TLIndex(t, p))

\* Resolving a position twice gives the same answer, and every resolved
\* position lies on the timeline. Without this a scrubber could creep.
MappingRoundtrips ==
    \A t \in NonEmptyTimelines, p \in Probe :
        /\ TLResolve(t, TLResolve(t, p)) = TLResolve(t, p)
        /\ TLResolve(t, p) >= 0
        /\ TLResolve(t, p) <= TLTotal(t)

PlaybackSessionSafety ==
    /\ TypeOK
    /\ PositionWithinTimeline
    /\ IdleIsQuiescent
    /\ FailedHasAReason
    /\ LoadedHasATimeline
    /\ SeekAckMatchesItsSeek
    /\ StopPreventsLateInstall
    /\ NoStaleResultCommits
    /\ SingleFlightLoad
    /\ HeldSeekBelongsToItsLoad
    /\ LatchImpliesSeekable
    /\ TimelineMappingIsTotal
    /\ MappingRoundtrips

\*---------------------------------------------------------------------------
\* Witnesses. Each is expected to be REFUTED: the refutation IS the proof that
\* the situation the invariants talk about is reachable, so that they are not
\* holding because nothing ever gets there. formal/VACUITY.md.
\*---------------------------------------------------------------------------
WLoadingReached      == phase # "loading"
WPlayingReached      == ~(phase = "playing" /\ ~TLIsEmpty(tl))
WPausedReached       == ~(phase = "paused" /\ ~TLIsEmpty(tl))
WFailedReached       == phase # "failed"
WIdleAfterUseReached == ~(phase = "idle" /\ gen > 0)
WHeldSeekApplied     == ~gHeldApplied
WHeldSeekDropped     == ~gHeldDropped
WStaleResultDropped  == ~gStaleDropped
WPositionSuppressed  == ~gPosSuppressed
WSameRequestIgnored  == ~gSameReqIgnored
WEmptyLoadBecameFailure == ~gEmptyLoadFailed
\* Two seeks outstanding under one generation: the situation DEFECT 2 is
\* about. Without this, SeekAckMatchesItsSeek could hold for want of a drag.
WTwoLiveSeeks ==
    ~(\E a, b \in acks : a.g = gen /\ b.g = gen /\ a.t # b.t)
\* A load still in flight across a stop: the situation StopPreventsLateInstall
\* is about. Without this it holds because no load ever outlives a stop.
WLoadOutlivesAStop == ~(phase = "idle" /\ stoppedThrough > 0 /\ loads # {})
\* A result arriving under a superseded generation at all: the situation
\* NoStaleResultCommits is about.
WStaleResultArrives == ~(\E g \in loads : g # gen)
=============================================================================
