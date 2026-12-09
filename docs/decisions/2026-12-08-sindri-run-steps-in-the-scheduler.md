# Sindri runs run steps in the scheduler, beside the actions

- Status: Accepted
- Date: 2026-12-08
- Supersedes: [2026-12-07-sindri-concurrent-check-run-steps](2026-12-07-sindri-concurrent-check-run-steps.md) (its batches, the `WorkspaceInfo` lane, the rejected alternatives "Serialize every check that writes to the workspace through a new `run_spec` field" and "Run every run step concurrently", and "Preparation stays serial"); [0114-sindri-built-in-behaviours](0114-sindri-built-in-behaviours.md) (its statements that fix targets and every other run step run one after another)

## Context

`sindri test` ran every action through one blocking scheduler run, then every run step one at a time on the main thread. Only `CheckInfo` run steps of `sindri run` and `sindri check` overlapped, in batches of consecutive checks, after the whole build. In CI this ran the slow workspace tests (`//:test-rules-consumer`, `//:test-terraform-rules`) one after another after every action, and a smoke test waited for every unrelated action before it started. The owner's acceptance criterion: `sindri test`, `run` and `check` run everything that can run concurrently, on every core, and the README states exactly what may overlap, for every kind of step.

Rule protocol 4 added `locks` to the run spec ([#105](https://github.com/mimiskelda/yggdrasil/pull/105)): run steps that name the same lock never run at the same time.

## Decision

- **One scheduler, one budget.** A run step is a node of the action scheduler (`ScheduledAction.step`). It depends on the actions of its target's closure and on the run steps of the nearest runnable targets it depends on, so it starts as soon as those finish. `-j` bounds actions and run steps together. The scheduler runs a step node through a hook the pipeline supplies; it knows nothing about tests, checks or tools.
- **What may overlap.** Every run step may run beside actions and other run steps, except: steps that name the same lock never overlap; a step whose rule declares `WorkspaceInfo` holds the built-in lock `workspace`; a step whose rule declares `FixInfo`, `PublishInfo` or `ServeInfo`, and a step given `-- args`, runs alone (it starts when nothing runs, and nothing starts until it ends). The built-in set is that lock and those behaviours. A lock is held while the step runs, all attempts included. The dispatcher takes the first ready node whose locks are free and that may start, so a blocked step never blocks other ready work, and with nothing running every ready node may start, so scheduling cannot deadlock.
- **The terminal.** In `sindri run` and `sindri check`, a step has the terminal (and runs alone) when it runs alone for a reason above, when it is a root whose rule declares neither `CheckInfo` nor `TestInfo`, or when it is the invocation's only run step (one root and no runnable dependency: every action is in its closure, so running alone costs nothing, and a lone check or test keeps colours and interactivity as before). Every other step runs captured and is printed whole under `From <label>:` when it ends, as check batches were. `sindri test` captures every step.
- **Failures.** A step whose dependencies failed or are incompatible is skipped with the same status as before, decided when its dependencies have ended, from the live action outcomes. Without `-k`, a failed or timed-out step, like a failed action, starts nothing further; what runs finishes. Results, the keep-going summary and the exit code follow the run order (dependencies first, then roots by label), not the order steps finished, so they stay deterministic.
- **Preparation moves to the workers.** A step's run directory, toolchains and spans are prepared and recorded on the worker that runs it. Toolchain installs were already locked per toolchain; reading artifact digests takes the scheduler mutex (`StepContext.treeEntries`), and `trace.Trace.span` takes a spin lock of its own.

## Alternatives rejected

- **A second scheduler (or pool) for run steps with its own `-j`**: two budgets oversubscribe the cores, and a step still could not start before the action phase ended.
- **A per-node completion hook that starts run steps from the pipeline**: the pipeline would need its own ready set and its own share of `-j`; putting steps in the graph reuses the scheduler's ready queue, slots, keep-going propagation and progress slots.
- **Keeping run steps in run order, overlapping only consecutive ones**: one slow step early in the order still holds back every later one.
- **Run-alone for every `sindri run` root**: checks and tests selected as roots by `sindri check` and `sindri test --affected` would lose the concurrency this exists for. Only roots that are neither keep the terminal.
- **`locks ["bun-install"]` on `bun_test`**: rejected by the owner; it serializes `//:test-rules-consumer` and `//:test-terraform-rules`, the two tests this change overlaps. See Consequences for the install race instead.
- **Recording trace spans after the scheduler ends**: a step can have several attempts and ends at any time; a spin lock on the trace is simpler than carrying every attempt's span out of the workers.

## Consequences

- Measured on this repository, warm caches, darwin arm64: `./sindri test //:test-rules-consumer //:test-terraform-rules //apps/sindri:smoke-help //apps/sindri:smoke-unknown-command` went from 23.6 s (the steps ran one after another: 13.9 s, 8.2 s, 0.5 s, 0.4 s) to 14.7 s and 15.4 s (two runs). In the trace the two Bun tests start together at 0.22 s, after `//:install`, and the smoke tests finish by 0.93 s, beside them; the run ends with the slowest test.
- A run step that writes shared state in the workspace must name a lock now, or it may race any other step, not only checks. Roc rules cannot name locks yet (the Roc platform's `RunSpec` lacks the field).
- Concurrent `bun install --frozen-lockfile` into a missing `node_modules` fails now and then (`ENOENT: failed copying files from cache to destination for package @types/node`: 5 of 920 installs, four at a time, on darwin with Bun's cache warm), while into an installed, current `node_modules` it writes nothing and never failed (0 of 800). The final tree was whole every time; the failure is the install's exit code, which fails the step. The non-hermetic `bun_test` targets and the `bun_*_workspace` checks therefore depend on `//:install`, whose run step installs once before them; their own installs then find `node_modules` current, and the tests still overlap.
- Dependency run steps of `sindri run` (a `zig_compile` `:native` step before smoke tests) now run captured; only roots that are neither checks nor tests, and steps that run alone, keep the terminal.

## Links

- Decisions [2026-12-07-sindri-concurrent-check-run-steps](2026-12-07-sindri-concurrent-check-run-steps.md), [0114](0114-sindri-built-in-behaviours.md), [2026-12-07-sindri-scheduler-lock-scope](2026-12-07-sindri-scheduler-lock-scope.md).
- `apps/sindri/src/engine/scheduler.zig` (`StepHook`, `StepContext`, `Locks`, `SharedState.takeReady`), `apps/sindri/src/engine/pipeline.zig` (`Steps`), `apps/sindri/src/engine/run_steps_e2e_test.zig`, `apps/sindri/src/engine/check_batch_e2e_test.zig`.
- `apps/sindri/README.md`, "What runs concurrently".
