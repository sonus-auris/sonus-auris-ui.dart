# Functional programming conformance

This repository is checked against the house functional-programming guidelines.
Functional programming here means nine specific things:

- **explicit inputs** — what a function needs arrives through its parameters
- **explicit outputs** — what a function produces leaves through its return type
- **immutable values** — bindings and fields do not change after construction
- **pure transformations** — same input, same output, no observable effect
- **typed errors** — failure is a value in the signature, not an escape
- **explicit state transitions** — state changes are named and returned
- **composition** — small named steps combined, rather than one long body
- **effects pushed outward** — I/O, clocks, randomness and logging live at the edge
- **illegal states excluded by types** — the compiler rejects what must not happen

Stateful code is not exempt from all of this. Websocket handlers, TCP
connections, stateful clients and actor loops legitimately hold mutable state, and
the scanner relaxes the mutability rules for modules whose path marks them as such
(`ws/`, `socket/`, `conn/`, `session/`, `pool/`, `cache/`, `stream/`, `actor/`,
`fsm/`, `state_machine/`). Everything else — typed errors, exhaustive matching,
composition, effects at the edge — still applies there. Likewise, modules that
*are* the outward edge (`main`, `bin/`, `effects/`, `io/`, `adapters/`, `infra/`,
`transport/`, `handlers/`, `routes/`, `db/`, `telemetry/`) are allowed to perform
effects: that is the point of pushing effects outward.

## Running the check

```sh
python3 tools/fp-conformance/fp_conformance.py .                    # report
python3 tools/fp-conformance/fp_conformance.py . --limit 200        # more detail
python3 tools/fp-conformance/fp_conformance.py . --json /tmp/fp.json
```

Stdlib Python 3 only — no toolchain, no dependencies, no network — so it runs
identically on a laptop and on a CI runner.

## The budget, and why CI is not red today

`tools/fp-conformance/budget.json` records the per-rule counts at the moment this
check was introduced: **1,880 findings across 177 files
and 52,192 lines**. CI compares against that budget and fails only when a
rule's count *increases*. The existing backlog blocks nobody; new violations do.

The budget is a ratchet. It should only ever move down. When you clear a class of
violation, re-baseline in the same commit as the fix:

```sh
python3 tools/fp-conformance/fp_conformance.py . \
    --write-budget tools/fp-conformance/budget.json
```

Raising the budget to turn CI green defeats the whole mechanism. Fix the code.

## Baseline for this repository

| rule | count | severity | principle | what it flags |
|---|---:|---|---|---|
| `DA008` | 661 | warn | pure transformations | in-place collection mutation |
| `DA003` | 399 | warn | immutable values | mutable (non-`final`) instance field |
| `DA005` | 384 | warn | typed errors | `throw` as control flow |
| `DA001` | 184 | warn | immutable values | `var` binding instead of `final` |
| `DA007` | 106 | warn | illegal states excluded by types | null assertion (`!`) suppresses a real case |
| `XX002` | 62 | warn | explicit outputs | long function body |
| `DA004` | 41 | warn | immutable values | `late` non-final binding |
| `DA009` | 21 | warn | illegal states excluded by types | `default:` arm defeats exhaustiveness |
| `XX001` | 13 | warn | composition | oversized module |
| `DA006` | 8 | warn | effects pushed outward | direct `print` in library code |
| `DA002` | 1 | error | explicit state transitions | top-level mutable variable |

## How to clear the top offenders

### `DA008` — in-place collection mutation

*pure transformations* · 661 occurrences at baseline

Build a new collection with spread or `followedBy`/`where`/`map` instead of mutating the caller's list.

### `DA003` — mutable (non-`final`) instance field

*immutable values* · 399 occurrences at baseline

Make the field `final` and produce a new instance with `copyWith`, so state transitions are explicit.

### `DA005` — `throw` as control flow

*typed errors* · 384 occurrences at baseline

Return a sealed `Result` union so the failure is part of the signature and the switch over it stays exhaustive.

### `DA001` — `var` binding instead of `final`

*immutable values* · 184 occurrences at baseline

Declare with `final` (or `const`); Dart infers the type either way.

### `DA007` — null assertion (`!`) suppresses a real case

*illegal states excluded by types* · 106 occurrences at baseline

Narrow with a null check or model absence in the type instead of asserting it away.

### `XX002` — long function body

*explicit outputs* · 62 occurrences at baseline

A body over 60 lines is usually several transformations. Extract named, individually testable steps and compose them.

### `DA004` — `late` non-final binding

*immutable values* · 41 occurrences at baseline

`late var` defers both initialisation and immutability. Prefer `late final`, or restructure so the value exists at construction.

### `DA009` — `default:` arm defeats exhaustiveness

*illegal states excluded by types* · 21 occurrences at baseline

Switch over a sealed class and list every subtype so a new variant becomes a compile error.

### `XX001` — oversized module

*composition* · 13 occurrences at baseline

Split into focused modules; the guidelines call for modularisation rather than a single large entry point.

### `DA006` — direct `print` in library code

*effects pushed outward* · 8 occurrences at baseline

Route through the ores-otel logger rather than writing to stdout from inside a transformation.

## Language-native enforcement

The Python scanner is the portable floor — it runs everywhere and costs nothing.
The real type-level enforcement belongs to each toolchain, and those configs ship
in this tree:

- **Rust** — `[lints.clippy]` in `Cargo.toml`. Run `cargo clippy --all-targets`.
- **TypeScript** — `eslint.fp.config.mjs`. Run `npx eslint -c eslint.fp.config.mjs .`
  (needs `eslint`, `typescript-eslint` and `eslint-plugin-functional` as devDependencies).
- **Dart** — `analysis_options.fp.yaml`. Add `include: analysis_options.fp.yaml`
  to `analysis_options.yaml`, then run `dart analyze`.

Those steps are deliberately **not** in the CI job. A toolchain install costs far
more Actions minutes than the Python pass, and we are budget-conscious about
runner time. Run them locally, and in the nightly job on the sibling `-test` org.
