# CI is the gate; workers run no local pre-flight

- Status: Accepted
- Date: 2026-12-08
- Supersedes: [0231](0231-macos-toolchain-job-on-main-only.md) (workers run the macOS toolchain and sandbox tests locally before pushing), [0221](0221-ci-on-every-branch-push-gates-merges.md) (native builds are still checked locally on darwin)

## Context

The rules told workers to run the lint, format, type and test suites before committing, the darwin native build check before pushing a change that affects native builds, and the macOS toolchain and sandbox tests before pushing a change that affects `//apps/sindri:test`. They came from hoddmimir, where CI ran on paid runners and local runs saved money, and were never revisited after [0221](0221-ci-on-every-branch-push-gates-merges.md) made CI run on every branch push here. This repository is public and runs on GitHub's free hosted runners ([0218](0218-ci-on-github-hosted-runners.md)). The local pre-flight duplicated a CI run of about five minutes, and `bun scripts/validate.ts` holds a machine-wide lock, so parallel worktrees waited behind each other for it.

## Decision

The owner decided on 2026-12-08 that CI on the free public runners is the gate. A worker pushes and lets the required check `Required checks` gate the merge. It does not run the full local suite, the darwin native check or the macOS toolchain tests as a pre-flight; while developing it runs only what it needs (`./sindri test --affected` or a single target). It rebases on `origin/main` only for a real conflict, never just because `main` moved, and never re-runs local suites after a rebase. `bun scripts/validate.ts` stays as an optional tool.

## Alternatives rejected

- None recorded.

## Consequences

- A darwin, Linux arm64 or native build break can reach `main`; it is caught by the macOS toolchain job, the Linux arm64 job or the release pipeline's native builds and fixed forward.
- Workers no longer wait on each other's local suites, and a branch is pushed as soon as it is ready.
- The workflows, `scripts/validate.ts` and the targets are unchanged; only the rules in `AGENTS.md`, `docs/standing-rules.md` and `CONTRIBUTING.md` change.

## Links

- [0221](0221-ci-on-every-branch-push-gates-merges.md), [0231](0231-macos-toolchain-job-on-main-only.md), [0218](0218-ci-on-github-hosted-runners.md), [2026-12-07-linux-arm64-sindri-tests-on-main](2026-12-07-linux-arm64-sindri-tests-on-main.md).
