# Sindri runs the check run steps of one invocation concurrently

- Status: Accepted
- Date: 2026-12-07
- Supersedes: [0114-sindri-built-in-behaviours](0114-sindri-built-in-behaviours.md) (its statement that checks that are workspace run steps run one after another)

## Context

Hermetic checks are cached actions and already run in parallel in the scheduler. Checks whose real work is a run step in the workspace (`//:lint`, `//:fmt-check`, `//:check`, `//:release-config-check`, the `zig_fmt_check`, `roc_format_check` and `roc_check` targets) ran one after another, as every `sindri run` run step does, with the terminal as stdin, stdout and stderr (hoddmimir issue 560, from 0114's E (b)). Run steps share the workspace and are not sandboxed, so running them together needs a rule for which may overlap and a defined behaviour for output, the progress tree, `-k` and timeouts.

The build rules state the contract: `CheckInfo` is "a check that writes nothing and reports a verdict" (`libs/roc/build-rules/README.md`). Of this repository's check run steps, only the three `bun_*_workspace` ones write to the workspace: each runs `bun install --frozen-lockfile` into the shared `node_modules` before its check, and Bun takes no lock on it. The cached checks' run steps exit at once without `-- args` (`StopUnlessArgs`) or only `cd` to the workspace, and `release_config_check`, `zig fmt --check`, `roc fmt --check` and `roc check` only read.

## Decision

- **Batches.** `sindri run` and `sindri check` keep the run order of 0114 (dependencies first, then the roots). Consecutive entries whose rule declares `CheckInfo`, none of which depends (transitively) on another, form a batch; a batch of two or more runs concurrently, up to `-j` at a time (the CPU count by default). Every other run step, and a batch of one, runs alone with the terminal, as before. A check that depends on another check's target starts a new batch, so it runs after it. With `-- args` nothing is batched: with arguments the cached checks' run steps replay the check (`StopUnlessArgs` lets them through), and the cached Bun ones then run `bun install` too, but they declare no `WorkspaceInfo`. `sindri check` takes no `-- args`, so it always batches.
- **Which checks overlap.** All `CheckInfo` run steps may overlap, as their contract says they write nothing. Those whose rule also declares `WorkspaceInfo` (the whole-tree checks: the three `bun_*_workspace` rules and `release_config_check`) form one lane that runs one at a time, beside the other checks. That keeps the `bun install` into `node_modules` from racing without any change to the rules or the rule protocol.
- **Output.** Each check in a batch runs with stdin closed and its stdout and stderr captured, spooled to `.sindri/run/` past 64 KiB as `sindri test` does ([2026-12-07-sindri-bound-run-step-and-ci-report-memory](2026-12-07-sindri-bound-run-step-and-ci-report-memory.md)). When it finishes, its output is printed to stderr in one piece under `From <label>:`, the format of action output, so output from different checks never interleaves. A check with no output prints nothing. Large output is streamed from the spool, not held. No log file is written: the output is printed in full, so the per-label log names of [2026-12-07-sindri-injective-log-file-names](2026-12-07-sindri-injective-log-file-names.md) are not needed here.
- **Progress tree.** It no longer stops before the first run step if that step is in a batch. A `run` phase lists the running checks with their elapsed time, and the blocks print above it. It stops before the first run step that gets the terminal.
- **Failures and `-k`.** Without `-k`, a failed or timed-out check starts no further check. The checks already running finish and print their output, which is cheap and shows every failure that has already happened. The run's result is that of the first failed check in run order: its exit code, or, for a timeout, the timed-out run target error. With `-k` every check runs, and failed and timed-out checks are reported in the keep-going summary as before.
- **Timeouts.** Each check keeps its own `timeout` and process-group kill.
- **Preparation stays serial.** Materializing a step's run directory and setting up its toolchains happen on the main thread before the batch starts, and the trace spans are recorded there after it ends. Only the processes run concurrently, so neither the toolchain set nor the trace needs locking.

## Alternatives rejected

- **Serialize every check that writes to the workspace through a new `run_spec` field** (a named lock or an `exclusive` flag): it changes the rule protocol and every `run_spec` constructor in the build rules. For this repository it would serialize the same three targets as `WorkspaceInfo` does.
- **Hoist `bun install` into one dependency run step of the three bun workspace checks**, so they could overlap each other: it changes the released rules' targets and needs every workspace to add the target. It is a possible follow-up if those checks grow slow.
- **A lock in the `bun_*_workspace` shell scripts** (`mkdir` or `flock`): a lock with stale-lock handling in portable shell, or a dependency on `flock`/`perl` that not every host has.
- **Cancel the running checks at the first failure without `-k`**: it hides failures that already happened and saves little, since checks are short.
- **Stream each check's output live with a label prefix**: lines from different checks interleave and tools that rewrite lines garble each other. The scheduler's action output already prints each action whole.
- **Capture a batch of one too**: tools lose the terminal (colours, interactivity) for no gain.
- **Run every run step concurrently**: fix, publish and serve steps write to the workspace or the outside world, or never finish.

## Consequences

- On this repository, warm caches, `./sindri check //...` (seven alternating runs each, darwin arm64): the run-step phase went from a median of 2.20 s to 1.80 s, and the whole command from 2.49 s to 2.20 s. `//libs/roc/build-rules:check` alone takes about 1.3 s and is the floor. Individual checks run somewhat slower while they share the CPU.
- Checks in a batch see no terminal, so tools print no colours and cannot prompt.
- The `CheckInfo` contract (a check writes nothing) now matters for correctness: a check run step that writes to the workspace must also declare `WorkspaceInfo`, or it may race another check.

## Links

- hoddmimir issue 560; decisions [0114](0114-sindri-built-in-behaviours.md), [0121](0121-sindri-retire-behavioural-tags.md) (`WorkspaceInfo`), [2026-12-07-sindri-bound-run-step-and-ci-report-memory](2026-12-07-sindri-bound-run-step-and-ci-report-memory.md).
- `apps/sindri/src/engine/pipeline.zig` (`runTarget`, `checkBatchEnd`, `runCheckBatch`, `CheckBatch`, `prepareRun`), `apps/sindri/src/engine/check_batch_e2e_test.zig`.
- `apps/sindri/README.md`, "sindri run".
