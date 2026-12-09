# Sindri probes bwrap on the first action, once per process

- Status: Accepted
- Date: 2026-12-09
- Supersedes: [0233](0233-sindri-probes-bwrap-before-using-it.md) (its "Probe once at start" decision and its rejection of a lazy probe)

## Context

[0233](0233-sindri-probes-bwrap-before-using-it.md) made `SandboxExecutor.init` run a no-op `/bin/sh -c :` under `bwrap` on Linux, and rejected probing on the first action because "init already runs once per command". An automated review (HM-204) found that reasoning no longer holds:

- `init` runs for every local build, run and test, including a build whose actions all hit the cache and never reach the executor. Those builds paid for a probe they never use.
- A workspace with label `plugin` stores (this one has two) builds its store plugins in a nested build first, which creates its own `SandboxExecutor`, so `init`, and the probe, ran twice per command.

One probe measured 2.6 ms (mean of 300 runs, Ubuntu 24.04 container, `hyperfine -N`).

## Decision

- The probe result lives in a `BwrapProbe`: a mutex and the cached choice. Sindri has one per process, and every `SandboxExecutor` uses it unless a test hands it another.
- `SandboxExecutor.init` no longer probes. `execute` asks the probe before staging the action, so the first action to run locally probes once for the whole process, the nested store-plugin build included, and a build with no local action never probes.
- `unsandboxedReason` asks the probe too, so `SINDRI_REQUIRE_SANDBOX` still fails before the first action when a build has actions.
- The probe itself, its fallback and its messages are unchanged from 0233.

## Alternatives rejected

- **Keep the eager probe and only share it across executors:** fixes the double probe but still charges every fully cached build.
- **A once-flag per executor:** the nested store-plugin build would still probe a second time when both builds run actions.

## Consequences

- A fully cached build on Linux spawns no extra process; a build with local actions spawns one per process instead of one per executor.
- The first action pays the probe, about 2.6 ms, under the probe mutex; actions starting at the same moment wait for it.
- The probe result is not freed before the process exits.

## Links

- HM-204
- [0233](0233-sindri-probes-bwrap-before-using-it.md), [2026-12-07-ci-runs-actions-under-bwrap](2026-12-07-ci-runs-actions-under-bwrap.md)
- `apps/sindri/src/engine/executor.zig`, `apps/sindri/src/engine/pipeline.zig`
