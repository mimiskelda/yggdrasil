# 0162. `validate.ts` checks the rebase after it takes the lock

- Status: Accepted
- Date: 2026-12-04

## Context

`scripts/validate.ts` ([0086](0086-local-checks-gate-merges.md)) refuses to run unless the branch contains `origin/main`, and queues behind other worktrees on a machine-wide lock. Two details were recorded only in its comments, which [0160](0160-no-code-comments.md) removes.

## Decision

- The rebase check runs in the re-executed process that holds the lock, not before it. Another worktree's `git fetch` can move `origin/main` while this run waits, and a check made before the wait would pass on a stale ref.
- The lock path can be overridden with `HODDMIMIR_VALIDATE_LOCK`. The tests set it so that they never wait for a real run.
- The holder writes `<lock>.holder` after it takes the lock, so a waiting run that finds no file yet reports "another worktree".

## Alternatives rejected

- Rationale not recorded.

## Consequences

- A run that waited a long time can fail the rebase check at once when it gets the lock. That is the intended result.

## Links

- `scripts/validate.ts`
- [0086](0086-local-checks-gate-merges.md); issue #757 (the lock under remote execution)
