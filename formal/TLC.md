# TLC as a second engine

Runner: [`scripts/check-tlc.sh`](scripts/check-tlc.sh) ·
Pin: [`scripts/tla2tools.lock`](scripts/tla2tools.lock) ·
Matrix: [`CHECKERS.md`](CHECKERS.md) ·
Models: [`README.md`](README.md), [`ASYNC_MODELS.md`](ASYNC_MODELS.md)

## Verification status

**Nothing described here has been executed.** This document, the script and the
pin file were written by inspection, in an environment with no network access
and no toolchain — `quint`, `node`, `java` and `tla2tools.jar` were all
unavailable. The only check that has been run is `bash -n` on the script and
`tomllib` on the lock file. No TLC result may be quoted from this repository,
until the commands below have been run and their output recorded. This is the
same standing caveat that the "Verification status" section of
[`ASYNC_MODELS.md`](ASYNC_MODELS.md) already carries for the models themselves:
they have not been typechecked either.

## Why a second engine at all

`[verification] backend = "apalache"` in every manifest is one engine class:
symbolic, SMT-based, bounded. It answers *"does this invariant hold on every
execution of at most `max_steps` transitions?"* by handing a formula to Z3.
Everything it can find and everything it can miss is a property of that one
encoding and that one solver.

TLC is a different engine class: explicit-state. It enumerates the reachable
state graph, breadth-first, hashing states as it goes. Three things follow.

1. **The bound goes away.** These models are finite by construction — the
   clocks, counters and sets are all bounded in the module. An exhaustive TLC
   run therefore covers *every reachable state at any depth*, not just states
   reachable within 12 transitions. That is a strictly stronger statement than
   the Apalache result on the same invariant.
2. **It fails differently.** Apalache fails by solver timeout on a hard formula;
   TLC fails by state explosion on a wide model. A model that defeats one may
   be tractable for the other, so the pair covers more than either.
3. **It can check liveness under fairness.** TLC checks temporal properties
   against the complete state graph with `WF_`/`SF_` fairness declared in the
   configuration. That matters here specifically: `realtime_connection.qnt` and
   `capture_resume.qnt` declare `temporal` properties whose documentation says
   outright that the fairness they need "is **not yet expressed in the
   module**". Because this repository must not modify the `.qnt` files, the
   fairness has to be added *outside* the model — and TLC's configuration
   language is where it can be. See "Fairness" below.

## What agreement between Apalache and TLC does and does not prove

**It does prove**, when both engines pass the same invariant on the same model:

- the invariant holds on every reachable state of *the model*, under the model's
  bounds and assumptions, with no dependence on a single checking algorithm, a
  single SMT solver, or a single set of solver heuristics;
- the invariant is not an artefact of Apalache's bounded horizon — TLC's
  exhaustive run had no such horizon;
- neither engine's encoding of the model silently dropped the property (a real
  failure mode: an invariant that a checker cannot even see is reported as
  vacuously true).

**It does not prove** any of the following, and no wording in a review should
suggest otherwise:

- **That the model matches the implementation.** Both engines read the *same*
  `.qnt` source. A modelling error — a missing action, an over-strong guard, a
  wrong abstraction of `WebSocketChannel` callbacks — is invisible to both, in
  exactly the same way. Agreement between them is agreement about the model, and
  says nothing about `lib/src/services/`. Only the ITF replay adapter that
  `[adapters.dart]` describes as `remaining_claims` would address that gap, and
  it does not exist yet. In this repository there is **no** checker that reads
  production Dart.
- **That the compilation was faithful.** TLC does not read the `.qnt`; it reads
  TLA+ that `quint compile --target=tlaplus` produced. A bug in that compiler
  is a common-mode failure across the pair. The compiled `.tla` is kept under
  `.formal-artifacts/tlc/` precisely so it can be read by a human.
- **Anything about a bound that was chosen too small.** Both engines inherit
  `[bounds]` from the manifest. Two connection epochs remain two connection
  epochs no matter how many checkers agree.
- **Anything about the assumptions in `[assumptions]`.** The compressed tick
  scales, the iOS interruption model, and the claim that a Dart stream's
  `onError`/`onDone` and `channel.ready` are independent deliveries are assumed
  by both engines identically.
- **That a defect invariant's counterexample is a real bug.** Two engines
  agreeing that `epoch_isolation` is violated means the *model* admits the
  trace. Whether the shipped Dart admits it is a question for a test.

Disagreement, on the other hand, is always informative, and always a bug in
*something*: in the model's translation, in one of the two checkers, in the
`.cfg` this script generates, or in an operator-name mapping. Never resolve a
disagreement by deleting one of the two runs.

## Where `tla2tools.jar` comes from, and how to pin it

TLC ships as a single fat jar — `tla2tools.jar` — published as a GitHub release
asset by the TLA+ project. `tlc2.TLC` (the checker), SANY (the parser), and the
TLA+ standard modules are all inside it. There is no separate TLC download and
no package-manager coordinate that this repository should depend on.

- Project: <https://github.com/tlaplus/tlaplus>
- Pinned release: **v1.8.0**
- Asset: `https://github.com/tlaplus/tlaplus/releases/download/v1.8.0/tla2tools.jar`

The machine-readable pin is [`scripts/tla2tools.lock`](scripts/tla2tools.lock).
`check-tlc.sh` reads the `sha256` out of it and refuses to run against a jar
that does not match.

**The checksum in that file is a placeholder.** It could not be filled in here:
there was no network access, so the jar was never fetched and never hashed.
The first person with network access must do this, in one commit:

```sh
mkdir -p formal/tools
curl -fsSL -o formal/tools/tla2tools.jar \
  https://github.com/tlaplus/tlaplus/releases/download/v1.8.0/tla2tools.jar
sha256sum formal/tools/tla2tools.jar
# paste the hex digest into the sha256 field of formal/scripts/tla2tools.lock
```

`formal/tools/.gitignore` keeps the jar itself out of the repository; only the
pin is committed. In CI, fetch it in the same way and let `check-tlc.sh` verify
the checksum — that is the whole point of the lock file, and it is why the
script fails closed rather than warning.

Java: every manifest declares `java = "21"` under `[toolchain]`, which is also
what the Apalache jobs already use. TLA+ 1.8.0 needs Java 11 or newer;
`check-tlc.sh` warns below 17 and refuses below that, so the TLC job can reuse
the same `actions/setup-java` step the Apalache job already has.

To try a different version without editing the pin, set `TLA2TOOLS_JAR` and
`TLA2TOOLS_ALLOW_UNPINNED=1`. A result produced that way is not reproducible
and must not be recorded as evidence.

## Running it

```sh
formal/scripts/check-tlc.sh list      # what would be checked, and how
formal/scripts/check-tlc.sh compile   # quint -> TLA+ only; no Java needed
formal/scripts/check-tlc.sh all       # compile, generate .cfg, run TLC

TLC_ONLY=realtime-connection-epoch-guard-v1 \
TLC_PROPERTY=eventually_joined \
  formal/scripts/check-tlc.sh all     # one property, for a fast loop
```

Artefacts land in `.formal-artifacts/tlc/<module>.<property>/`: the compiled
`.tla`, the generated `.cfg`, the TLC log, and TLC's `states/` directory.
Read the compiled `.tla` at least once. It is the actual input to TLC, and it
is the artefact that reveals a compilation problem.

Run `compile` before `all` on any machine where the toolchain is new. It needs
only Node, it is fast, and it separates "quint cannot compile this model" from
"TLC rejected the configuration" from "the property is false".

## What the script does, precisely

Once per (model, property) named in a manifest's `[verification.cross_check]`:

1. `quint compile --target=tlaplus --main=… --init=… --step=… --invariant=…`
   into `<module>.tla`. One compile per property, rather than one per model, so
   that a failure names itself — the same reason `PRESENCE_SESSION.md` lists
   per-invariant `quint verify` runs.
2. Resolve `init`, `step` and the property against the operators the compiler
   *actually emitted*, by grepping the generated file. If a name is missing the
   script prints every top-level operator it found and stops. This is deliberate:
   a `.cfg` naming an operator that does not exist produces a much worse error
   from TLC than from a grep.
3. Write the `.cfg`. For an invariant that is `INIT`/`NEXT`/`INVARIANT`. For a
   temporal property it is `SPECIFICATION Spec` / `PROPERTY …`, against a
   generated wrapper module (below).
4. Run `java -cp tla2tools.jar tlc2.TLC`, tee the log, and report TLC's own
   state accounting: states generated, distinct states, states left on queue,
   and the depth of the complete state-graph search.

`defect_invariants` are handled under the expected-failure convention that
[`ASYNC_MODELS.md`](ASYNC_MODELS.md) established: a counterexample is the
deliverable, and an *unexpected pass* is
reported as a failure of the run, because it means either that a fix landed
(promote the entry into `invariants`) or that a guard was tightened until the
defective trace stopped being reachable in the model.

## Fairness

A temporal property is meaningless without a fairness constraint: without one
the checker reports the trivial counterexample in which the system stutters
forever. The Quint modules do not state their fairness — `ASYNC_MODELS.md` says
so explicitly, and this work is not permitted to modify them.

So `check-tlc.sh` adds it outside the model, in a wrapper:

```tla
---------------------------- MODULE capture_resume_TLC ----------------------------
EXTENDS capture_resume
TLCVars == << s >>
Spec == init /\ [][step]_TLCVars /\ WF_TLCVars(step)
===================================================================================
```

That default is **weaker than what the model documentation assumes**. Every
model here has an `idle` disjunct, so `step` is always enabled, and weak
fairness on the whole relation only demands that *some* state-changing step be
taken infinitely often. The documented assumptions are per-action — weak
fairness on `dial_from_timer` and `join_reply` for `realtime_connection`, and on
the watchdog tick branches and `restart_start_succeeds` for `capture_resume`.

A manifest may therefore point `cross_check.fairness_module` at a hand-written
wrapper under `formal/tlc/`, with `@@MAIN@@`, `@@INIT@@` and `@@STEP@@`
substituted in. Those overrides name individual compiled operators, so they are
the part of this setup most likely to break first; `check-tlc.sh` will tell you
which name it could not resolve.

## Compatibility hazards

`quint compile --target=tlaplus` exists to feed **Apalache**, not TLC. The TLA+
it emits is a dialect. These are the failures to expect first, none of which has
been observed here because nothing has been run:

- **`EXTENDS Apalache` / `EXTENDS Variants`.** TLC cannot resolve those from
  `tla2tools.jar`. Copy `Apalache.tla` and `Variants.tla` out of an Apalache
  distribution's `src/tla` directory into the run's output directory. The script
  detects this case and prints the instruction.
- **Operator-name mangling.** The `.cfg` names `init`, `step` and the property
  exactly as the manifest spells them. Step 2 above exists because that
  correspondence is an assumption, not a guarantee.
- **`nondet … oneOf()`.** These compile to existential quantification over a
  finite set, which TLC handles. If any of them compiles to `Apalache!Gen`
  instead, TLC cannot check that model at all and the model would have to be
  reached a different way.
- **State explosion.** This is the likeliest outcome for `segment_lifecycle`,
  whose clock runs to seven and which carries two sets alongside a dozen scalar
  fields. If an exhaustive run does not terminate, set
  `mode = "simulate"` in that manifest's `cross_check` (or `TLC_MODE=simulate`)
  to get randomized deep traces instead. **Say which mode produced a result
  whenever one is quoted**: simulation is not exhaustive, and a simulate-mode
  TLC pass is weaker evidence than the bounded Apalache proof it is supposed to
  be cross-checking.
- **Records with many fields.** TLC evaluates `[s EXCEPT !.field = …]` fine, but
  a compiler that emits a full record literal per action multiplies the work.
  Watch the states-per-minute figure in the log.

If the compiler output turns out to be unusable for TLC, that is a real finding
and belongs in `CHECKERS.md` as "one engine, and here is why" — not as a
silently skipped job.
