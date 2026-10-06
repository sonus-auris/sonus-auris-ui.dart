# Agent guidelines — sonus-auris-flutter

Dart/Flutter client — always-on rolling-window audio recorder (a dashcam for audio).

## Instruction discovery

- Resolve the real path of `$PWD`, walk its ancestors through the filesystem root, and load every readable `AGENTS.md` or `agents.md` in root-to-leaf order.
- Do not search sibling directories. Deduplicate canonical paths, detect symlink cycles, and report unreadable instruction files.
- At this repository root, `AGENTS.md` is canonical. Do not add a case-only `agents.md` sibling: the two paths collide on common case-insensitive filesystems. The `.claude/CLAUDE.md`, `.gemini/GEMINI.md`, and `.openai/AGENTS.md` files are compatibility pointers to this file.

## Linear mapping

- GitHub organization: `github.com/sonus-auris`.
- Linear project: `github.com/sonus-auris` in the Denman workspace.
- Locate or create the matching Linear issue before substantial work, and record PR links, tests, blockers, and remaining work there.

## Desktop implementation parity

- Sonus Auris actively maintains two desktop implementations: this repository's Flutter recorder/console apps and `sonus-auris/sonus-auris-desktop.rs` in Rust.
- Implement user-facing desktop features, privacy controls, lifecycle behavior, and bug fixes in both desktop applications unless a tracked design decision explicitly marks a capability as platform-specific or intentionally deferred.
- Keep behavior, terminology, defaults, retention limits, consent text, authentication requirements, cloud contracts, and release expectations aligned across the Rust and Flutter desktop implementations.
- When a change lands in only one desktop repository, create or update the paired Linear issue and document the remaining parity work in the PR.
- Shared protocol/schema behavior belongs in the existing Sonus Auris interface or backend contracts; do not create a third UI-components repository merely to share widgets between Rust and Flutter.

## Flutter and privacy invariants

- The default local plaintext rolling-audio retention ceiling is 100 hours. Do not increase it, silently make it unlimited, or bypass expiration enforcement.
- Preserve on-device encryption before upload and platform secure storage for keys/tokens. Never log credentials, authorization headers, recording keys, or raw audio.
- Supabase public client configuration may be embedded as intended; service-role and backend/object-store secrets must never enter Flutter builds.
- Keep passwordless authentication, account deletion, consent, recording indicators, permissions, and user-controlled location/analysis/backup behavior testable and explicit.
- Store publication must remain gated through protected workflows and signing credentials. Never publish, sign, notarize, or upload without the configured protected environment and explicit release inputs.
- Generated installers and mobile artifacts belong in CI/release storage, not the repository.
- Run Flutter formatting/analyze/tests, platform compilation, emulator/permission integration, release-tooling validation, and applicable desktop/mobile build checks before merge.

## Command safety — STRICT

Never run destructive or irreversible shell commands. Remove or move tracked files through git so changes remain recoverable.

- Do not use raw `rm`, recursive deletion, raw `mv` of tracked files, mass truncation, `git reset --hard`, `git clean -fdx`, mass restore, stash destruction, forced ref deletion, or force-pushes.
- Prefer `git rm`, `git mv`, single-path `git restore`, `git revert`, normal `git stash`, focused edits, commits, and feature branches.
- Stop and ask the operator before any genuinely destructive or binding action.

## Syncing with the remote

1. Inventory local branches, worktrees, uncommitted changes, and relevant remote refs. Preserve all valid work.
2. Commit or safely stash intended work before integrating incoming changes.
3. Run `git fetch --all --prune`.
4. Integrate upstream with merge-based history; do not rebase shared work.
5. Resolve conflicts semantically: do not merely choose ours or theirs. Merge the intended behaviors conceptually.
6. Grep for `<<<<<<<`, `=======`, and `>>>>>>>`; repeat review and tests until no conflict markers remain.
7. Run the complete Flutter and release-safety test matrix.
8. Push the feature branch, merge through a green PR, and verify local and remote `main` contain the same intended commits.

Never `git rebase` or force-push to perform a shared synchronization.

## Functional programming conformance

This repository carries an FP conformance ratchet. Before you land a change:

```sh
python3 tools/fp-conformance/fp_conformance.py .
```

CI compares your findings against `tools/fp-conformance/budget.json` and fails
only when a rule's count *increases*. Do not raise the budget to get green — fix
the new violations. When you clear a class of violation, lower the budget in the
same commit with `--write-budget`.

The principles, the rule codes and the remedy for each are in `FP-GUIDELINES.md`.

## Repository-local Git worktrees

- Create or use a Git worktree only when the human operator explicitly authorizes it for the current task. Concurrency or a dirty checkout is not permission by itself.
- Put every authorized worktree at `<repository-root>/tmp/worktrees/<name>`; from the repository root, use `./tmp/worktrees/<name>`. Never place worktrees beside repositories or organization directories.
- Keep `tmp`, `temp`, `tmp/worktrees`, and `temp/worktrees` ignored in the repository-root `.gitignore`. Do not commit files from those directories.
- Relocate or remove a worktree only when the operator explicitly requests it. Before removal, preserve and publish intended changes, verify its commit is represented on the target branch, and confirm there are no tracked, untracked, ignored-sensitive, or in-use files that must survive. Remove it with `git worktree remove <path>` without `--force`; never delete a worktree directory with `rm`.
