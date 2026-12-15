# bwrap sandboxes die with Sindri, and the timeout's SIGTERM skips outer bwrap

- Status: Accepted
- Date: 2026-12-15
- Supersedes: [0030](0030-sindri-action-timeouts.md) (which group a sandboxed action's SIGTERM goes to), [2026-12-15-captured-actions-run-in-their-own-session](2026-12-15-captured-actions-run-in-their-own-session.md) (its rejection of `bwrap --new-session`)

## Context

A sandboxed action outlived a Sindri that was SIGKILLed: nothing tied bwrap to Sindri, so the action kept running and held its sandbox (HM-248, a follow-up of HM-228). `bwrap --die-with-parent` was left out because, with `--unshare-pid`, the timeout's SIGTERM to the action's process group also reaches outer bwrap, which dies at once; `--die-with-parent` then SIGKILLs the sandbox's PID 1 and with it the whole PID namespace, so the action never gets its grace period ([0030](0030-sindri-action-timeouts.md)).

With `--die-with-parent`, bwrap 0.11 sets `PR_SET_PDEATHSIG(SIGKILL)` in outer bwrap (bound to Sindri), in the sandbox's PID 1 (bound to outer bwrap) and in the action. With `--new-session`, the sandbox's PID 1 calls `setsid` before it forks the action, so PID 1 and the action form their own process group, numbered by PID 1's pid as Sindri sees it. With `--info-fd`, outer bwrap writes that pid (`"child-pid"`) to a descriptor in one small write, then closes it.

## Decision

- **Sindri starts bwrap with `--die-with-parent --new-session --info-fd <fd>`.** Sindri still spawns bwrap in its own session, so the watchdog's group (`-pid`) is outer bwrap's.
- **At a timeout the watchdog sends SIGTERM to the sandbox's group**, read from the info pipe without blocking, not to outer bwrap's. The sandbox's PID 1 has no SIGTERM handler, so a signal from Sindri's namespace does not reach it; the action and its children get SIGTERM, and outer bwrap stays alive through the grace period. When the action exits, PID 1 and outer bwrap exit with its status. After the grace period the watchdog SIGKILLs both groups. If the pid cannot be read (bwrap has not cloned yet), SIGTERM goes to outer bwrap's group as before.
- **Every other kill is unchanged**: Sindri's interrupt handler and its error paths SIGKILL outer bwrap's group, and `--die-with-parent` takes the sandbox down with it.
- **When Sindri dies**, outer bwrap gets SIGKILL from the kernel, and so in turn do PID 1 and the namespace. `PR_SET_PDEATHSIG` fires when the thread that spawned the process exits, not only the process: the action is spawned by the thread that runs `process_group.runCaptured`, which blocks until the action is reaped, so it cannot exit first.

## Alternatives rejected

- `PR_SET_PDEATHSIG` set by Sindri on outer bwrap: `posix_spawn` offers no hook between fork and exec ([2026-12-15-captured-actions-run-in-their-own-session](2026-12-15-captured-actions-run-in-their-own-session.md)), and on its own it kills only outer bwrap, which leaves the sandbox running without `--die-with-parent`. bwrap's `--die-with-parent` already sets it on outer bwrap.
- bwrap forwarding SIGTERM: bwrap 0.11 has no such option.
- Spawning outer bwrap with SIGTERM ignored or blocked: the disposition and mask are inherited across bwrap's fork and exec, so the action would not see SIGTERM either.
- Signalling every process in the group except outer bwrap (a `/proc` scan): racy against processes forked during the scan.
- A lifeline process forked at startup that kills the live groups when Sindri's end of a pipe closes: portable and it would also cover macOS, but it adds a resident process to every run and moves the group registry into shared memory; recorded as a candidate for the macOS gap (HM-488).

## Consequences

- On macOS, and on Linux without a usable bwrap, captured actions still outlive a SIGKILLed Sindri (HM-488). SIGINT, SIGTERM and SIGHUP are covered there by the interrupt handler.
- The action runs in a session nested in the one Sindri creates; it still has no controlling terminal.
- bwrap's info JSON is parsed only for `"child-pid"`.

## Links

- HM-248, HM-228, HM-247, HM-488; [0030](0030-sindri-action-timeouts.md).
- `apps/sindri/src/engine/executor.zig` (`appendBwrapArgs`), `apps/sindri/src/engine/process_group.zig` (`watch`); `apps/sindri/README.md`, "Network" and "Timeouts".
