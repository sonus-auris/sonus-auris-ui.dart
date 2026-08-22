# Formal verification

This directory contains product-owned executable specifications for the
correctness-critical Sonus Auris client protocols. The shared Rust runner
tracked in DEN-565 will eventually discover `fm.toml`, execute the selected
backend, normalize ITF traces, and replay them through language adapters. The
product model remains next to the Dart implementation it describes.

## Capture lifecycle control model

`capture_lifecycle.qnt` independently specifies the microphone control protocol
implemented by `lib/src/app/capture_lifecycle_machine.dart`. Its stable states
are `stopped`, `recording`, `paused`, and `failed`; `starting`, `stopping`, and
`restarting` are transitional states with exactly one active operation
generation and one awaited side effect.

The aggregate invariant `capture_lifecycle_safety` checks that:

1. stable states never retain asynchronous authority or pending effects;
2. transitional states always have exactly one current generation, operation,
   and effect;
3. phases agree with their operation/effect combinations;
4. failure is explicit and confined to the recoverable `failed` state;
5. restart uses one generation across its stop and start stages; and
6. a late completion without current authority is a stuttering step.

The Quint model bounds operation generations to three. The production reducer
uses monotonically increasing Dart integers and checks the same structural
invariants before and after every transition. The Dart test performs explicit
bounded state-space exploration against the production reducer, including
current, stale, and future completions, cancellations, failures, rejected
inputs, and recovery observations.

## First model: encrypted segment lifecycle

`segment_lifecycle.qnt` models one rolling audio segment through:

```text
pending -> uploading -> uploaded
                 \-> failed -> uploading (retry)

local plaintext
  -> encrypted network body
  -> one logical remote object
  -> verified remote acknowledgement
  -> optional permanent copy
  -> tombstone-before-delete retention
  -> local metadata convergence after restart
```

The finite model keeps two upload generations, direct-S3 and backend-mediated
completion, two derived local artifacts, one logical remote object, and every
retention-journal stage. This is enough to exercise retry identity, stale
results, partial remote success, encryption failure, process restart, the fixed
plaintext deadline, free-space policy, and crashes during deletion.

### Source correspondence

| Model concept | Dart implementation |
| --- | --- |
| persisted upload status and remote/local metadata | `lib/src/models/recording_segment.dart` |
| single-flight upload drain and retry-visible `uploading` | `lib/src/app/app_controller.dart` |
| direct S3 encryption-before-PUT and stable object key | `lib/src/services/s3_storage_client.dart` |
| backend encryption, presign, PUT, and completion acknowledgement | `lib/src/services/sound_recorder_backend_client.dart` |
| atomic index, artifact inventory, retention journal, and restart replay | `lib/src/services/segment_index.dart` |
| fixed 100-hour plaintext deadline | `lib/src/retention/local_retention_policy.dart` |

## Checked safety properties

The aggregate invariant `segment_lifecycle_safety` checks:

1. network audio is never represented as sent unless it was sealed on-device;
2. `uploaded` and permanent-copy states require a verified remote key and an
   acknowledged upload generation;
3. retries preserve one logical remote-object identity;
4. a backend PUT without completion, or a direct sidecar failure, cannot publish
   the segment as uploaded;
5. volatile upload state may disappear on restart without losing persisted
   acknowledgement or moving the retention deadline;
6. derived artifacts are deleted before canonical audio, and index/tombstone
   stages remain crash-consistent;
7. free-space deletion requires an uploaded or permanent copy;
8. unbacked plaintext deleted at the retention deadline becomes an explicit
   failed/error state rather than a false success;
9. logical time cannot progress beyond the fixed deadline while plaintext
   remains; crossing the boundary first persists the deletion tombstone;
10. active, sealed, acknowledged, and stale upload generations remain coherent.

`segment_lifecycle_test.qnt` adds deterministic traces for direct and backend
success, blocked plaintext egress, encryption failure, backend completion,
sidecar partial failure and retry, restart-visible upload retry, stale-result
suppression, free-space deletion, deadline deletion, and crashes at two journal
stages.

## Exact bounds and claim strength

This is a finite design model, not yet a proof that every Dart execution refines
the model. CI records the exact bounds in `fm.toml`:

- one segment;
- two upload generations;
- one logical remote object;
- two derived local artifacts;
- two upload modes;
- four retention-journal stages;
- a four-tick fixed deadline representing the product's 100-hour ceiling;
- logical time through seven.

The logical clock is an abstraction. The model treats retention enforcement as
urgent at the deadline: the journal is persisted at the boundary and logical
time cannot progress until local deletion converges. This checks that retries,
offline state, provider failures, and restarts cannot extend the deadline. It
does not establish a real-device upper bound for filesystem scheduling latency.

- `quint test` validates named deterministic traces and exports ITF artifacts.
- `quint run` performs randomized exploration, checks the aggregate invariant,
  and requires important states to be reachable.
- `quint verify` uses Apalache for exhaustive bounded checking on pushes to
  `main`, scheduled runs, and manual dispatch.
- The future Dart adapter will inject clock, filesystem, encryptor, network,
  identity, and crash points, then compare a canonical abstract state after
  each ITF action.
- Unbounded liveness is not claimed. Crash recovery requires the explicit
  assumption that the app eventually restarts and is allowed to complete the
  retained journal.

## Local commands

```bash
QUINT_PACKAGE='@informalsystems/quint@0.32.0'

npx --yes --package="$QUINT_PACKAGE" quint typecheck formal/segment_lifecycle.qnt
npx --yes --package="$QUINT_PACKAGE" quint typecheck formal/segment_lifecycle_test.qnt
npx --yes --package="$QUINT_PACKAGE" quint typecheck formal/capture_lifecycle.qnt
npx --yes --package="$QUINT_PACKAGE" quint test \
  formal/segment_lifecycle_test.qnt \
  --main=segment_lifecycle_test \
  --match='.*Test$'
npx --yes --package="$QUINT_PACKAGE" quint run \
  formal/segment_lifecycle.qnt \
  --main=segment_lifecycle \
  --max-samples=10000 \
  --max-steps=35 \
  --invariant=segment_lifecycle_safety \
  --witnesses \
    direct_upload_reached \
    partial_remote_without_ack_reached \
    retry_generation_reached \
    retention_tombstone_reached \
    unbacked_retention_failure_reached
npx --yes --package="$QUINT_PACKAGE" quint run \
  formal/capture_lifecycle.qnt \
  --main=capture_lifecycle \
  --max-samples=10000 \
  --max-steps=20 \
  --invariant=capture_lifecycle_safety \
  --witnesses \
    recording_reached \
    paused_reached \
    failed_reached \
    two_stage_restart_reached
```

Java 17 or newer is required for bounded `quint verify`.

## Next implementation slice

Extract deterministic transition seams from the existing Dart services without
moving policy into a second implementation. Add a JSON-lines adapter that:

1. accepts the versioned DEN-565 action protocol;
2. injects logical time, stable IDs, filesystem outcomes, encryption outcomes,
   HTTP responses, and crash points;
3. exposes only canonical segment, remote-acknowledgement, and tombstone state;
4. replays generated ITF traces; and
5. turns every mismatch into a minimized Dart regression test.

TypeScript implementations of the same business protocol should consume the
same trace corpus rather than translating the model into framework-specific
state graphs.
