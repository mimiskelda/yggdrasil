# 0030. Sindri action timeouts: a process group per action, limits outside the action key

- Status: Accepted
- Date: 2026-11-29

## Context

A pull request's CI hung for over 30 minutes in one Sindri test action, and nothing in the log named the target (#229). `bun test` misses a test file that blocks its event loop, and `zig build test` has no per-test timeout. Sindri had no limit on how long an action or run target may run.

## Decision

- **One limit for actions and run targets.** `zig_test`, which the issue names, is a run target, so the limit covers both. It is resolved per target: the target's own `timeout` child in BUILD.kdl, else the `rule` entry for its rule in WORKSPACE.kdl's `timeout` block, else that block's default, else 10 minutes. The default is below the 15-minute CI checks job (#230), and the Sindri test suite, the slowest current action, takes well under a minute once compiled. WORKSPACE.kdl sets `none` for `bun_run` (dev servers, Pulumi, benchmarks) and `npm_publish` (it may wait for a one-time password), and 25 minutes for the cold release builds (`zig_compile`, `release_asset`), which are below the 30-minute native-build job.
- **Kill the process group, SIGTERM first.** Each action and run target with a limit starts in its own process group, and a watchdog sends the group SIGTERM and, 10 seconds later, SIGKILL, so `bwrap`, shells and test workers die with it. The Bun rules' action script sends Bun's output to a log that its EXIT trap prints on failure; SIGKILL would skip the trap and lose the output, so the script traps SIGTERM and exits through the EXIT trap. Sindri kills every live group on SIGINT, SIGTERM and SIGHUP, because a child in its own group no longer gets the terminal's Ctrl-C.
- **A run target with a terminal on stdin stays in Sindri's group.** A background group that reads the terminal is stopped by SIGTTIN. At the limit only that process is killed.
- **A timeout is a failure.** It is reported like a non-zero exit, with the label, the limit and the output so far, and it is never written to the local action cache or uploaded to the remote cache.
- **Not part of the action key.** A limit does not change what a successful action produces, so changing it re-runs nothing. Like `tags`, `timeout` belongs to Sindri and never reaches a rule.

## Alternatives rejected

- Putting the limit in the action (a field or a platform property): it would become part of the action key, so changing the workspace default would invalidate every cached result.
- A rule-level attribute set by each Roc rule: every rule's action and run-spec records would need a new field. A WORKSPACE.kdl entry per rule covers the same cases without touching the rules.
- Killing only the direct child (what `std.process.run` does on timeout): the test runner's workers would survive and keep the output pipes open.
- SIGKILL alone: a wrapper that logs to a file never gets to print it. Streaming the Bun log to Sindri as it is written (`tee`) would also work, but changes how every Bun action reports its exit status.
- Handing the terminal to the child's group (`tcsetpgrp`), as a shell does: more terminal state to restore on every exit path, for the case of an interactive run target with a limit.
- No default (opt-in limits): the hang in #229 happened in a target nobody expected to hang.

## Consequences

- Remote execution does not send the limit to the worker yet (REAPI `Action.timeout`, which would change remote action digests); follow-up issue in the pull request.
- A process that leaves its group (`setsid`) and keeps the output pipe open still blocks Sindri after the kill.
- A long run target needs `timeout "none"` or a longer limit on the target, or a `rule` entry.

## Links

- #229 (this change), #230 (job-level `timeout-minutes`).
- `apps/sindri/README.md`, "Timeouts"; `apps/sindri/src/engine/process_group.zig`; `apps/sindri/src/loader/timeout.zig`.
