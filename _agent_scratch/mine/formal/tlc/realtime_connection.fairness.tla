\* Fairness wrapper for TLC's temporal checks on `realtime_connection`.
\*
\* WHY THIS FILE EXISTS. ASYNC_MODELS.md says of both temporal properties:
\*
\*   "Both temporal checks assume weak fairness on `dial_from_timer` and
\*    `join_reply`, which is **not yet expressed in the module**. Without a
\*    fairness constraint the checker may report a trivial stuttering
\*    counterexample instead of the intended one."
\*
\* This change is not permitted to modify realtime_connection.qnt, so the
\* fairness is stated here instead, in a module that EXTENDS the compiled one.
\* That is the concrete thing TLC adds over the Apalache path: the fairness
\* lives in the checker's input rather than having to be added to the model.
\*
\* NOT EXECUTED, AND NOT PARSED. There was no toolchain available. In
\* particular the operator names below are the names as they appear in the
\* .qnt; whether `quint compile --target=tlaplus` preserves them is an
\* ASSUMPTION. check-tlc.sh resolves @@INIT@@ and @@STEP@@ against the compiled
\* module and fails loudly if those are missing, but it cannot check the action
\* names below. If SANY rejects this file, read the compiled module under
\* .formal-artifacts/tlc/<module>.<property>/ and correct the names here.
\*
\* check-tlc.sh substitutes @@MAIN@@, @@INIT@@ and @@STEP@@ before handing this
\* to TLC. Do not substitute them by hand.
---------------------------- MODULE @@MAIN@@_TLC ----------------------------
EXTENDS @@MAIN@@

TLCVars == << s >>

\* Weak fairness on the reconnect timer and on the join reply, as documented.
\* `dial_bind`, `ready_ok` and `join_reply` take an epoch parameter, so those
\* constraints are universally quantified over the epoch domain: whichever
\* socket is bound, its callbacks must eventually fire if they stay enabled.
\*
\* REVIEW POINT -- this is BROADER than ASYNC_MODELS.md names. It adds
\* `dial_bind` and `ready_ok`, because the chain from a configured client to
\* `joined` runs dial_from_timer -> dial_bind(e) -> ready_ok(e) ->
\* join_reply(e), and weak fairness on only the first and last links still
\* permits a run that dials and then never binds. Whether that is the intended
\* environment assumption is a judgement call about the model, and it should be
\* settled before any `eventually_joined` result is read: too much fairness
\* turns a real counterexample into a spurious pass.
\*
\* Deliberately NOT fair on `transport_failure`, `ready_error`, `stream_error`,
\* `client_signed_out`, `dial_cancel` or `tick`. Those are environment and
\* failure actions; requiring them to happen infinitely often would assume away
\* the very executions the properties are about.
Fairness ==
    /\ WF_TLCVars(dial_from_timer)
    /\ \A e \in EPOCHS : WF_TLCVars(dial_bind(e))
    /\ \A e \in EPOCHS : WF_TLCVars(ready_ok(e))
    /\ \A e \in EPOCHS : WF_TLCVars(join_reply(e))

Spec == @@INIT@@ /\ [][@@STEP@@]_TLCVars /\ Fairness

=============================================================================
