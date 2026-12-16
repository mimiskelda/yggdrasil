# A lifeline process kills captured actions when Sindri dies

- Status: Accepted
- Date: 2026-12-16
- Supersedes: [2026-12-15-bwrap-sandboxes-die-with-sindri](2026-12-15-bwrap-sandboxes-die-with-sindri.md) (its consequence that captured actions outlive a SIGKILLed Sindri on macOS and without bwrap, and its deferral of the lifeline)

## Context

On macOS, where actions run in a temp dir, and on Linux when bwrap is missing or unusable, a captured action is spawned with `posix_spawn` and `POSIX_SPAWN_SETSID` ([2026-12-15-captured-actions-run-in-their-own-session](2026-12-15-captured-actions-run-in-their-own-session.md)) and nothing ties it to Sindri. When Sindri is SIGKILLed or crashes before its interrupt handler runs, the action and everything it started keep running, holding their exec root under `.sindri/sandbox`, CPU and ports (HM-488). Under bwrap, `--die-with-parent` already covers this. The issue proposed a lifeline process; [2026-12-15-bwrap-sandboxes-die-with-sindri](2026-12-15-bwrap-sandboxes-die-with-sindri.md) recorded it as the candidate.

## Decision

- **Started lazily, just before the first child that Sindri registers in its own group is spawned** (`ensureLifeline` in `runCaptured`): a captured action or run step, or a run target with a limit and no terminal. Sindri moves the 256-slot registry of live groups to a `MAP_SHARED | MAP_ANONYMOUS` page, copies what it held, and forks the lifeline; Sindri keeps the write end of the lifeline's pipe, the lifeline the read end. Registration, the interrupt handler and timeouts use the registry as before. Threads that spawn while the lifeline starts wait for it. A command that starts no such child (`help`, `query`, a build whose actions all hit the cache) neither maps nor forks: `main` only creates the pipe (`enableLifeline`). Measured on Linux x64 with one binary, `sindri help` took a median 3.25 ms with a fork at start-up against 2.93 ms without (400 runs each), and about 0.05 to 0.1 ms more with only the shared mapping at start-up (interleaved runs: 3.02 against 2.95 ms, 2.42 against 2.30 ms); the gate's millisecond scenarios would see either.
- **The lifeline** calls `setsid` (no terminal, no job-control stop or Ctrl-C, outside any group kill aimed at Sindri's job), ignores SIGINT, SIGTERM, SIGHUP, SIGQUIT and SIGPIPE, moves the read end to descriptor 0 and closes every other descriptor (`close_range` on Linux; a loop up to `RLIMIT_NOFILE`, at most 65,536, elsewhere). Closing matters because the fork happens mid-run: the lifeline would otherwise hold the write ends of pipes another thread has just created for a child, so Sindri would never see that child's output end, and Sindri's own stdout and stderr. It blocks in `read`; on end of file it sends SIGKILL to every registered group and exits. A read error other than `EINTR` makes it exit without killing anything. It only makes system calls after the fork, so forking a multithreaded Sindri is safe.
- **The write end never reaches a child.** The pipe is created with `O_CLOEXEC` at the start of `main`, while Sindri has one thread. Darwin has no `pipe2`: std creates the pipe and then sets `FD_CLOEXEC` with `fcntl`, and a spawn on another thread in between would inherit both ends (HM-508). Creating the pipe mid-run, at the lazy fork, would rely on that atomicity; one pipe per command costs microseconds. Every exec'd child (actions, run steps, git, tar) then drops the write end; `posix_spawn` file actions dup only stdio, the `ZIG_PROGRESS` descriptor and bwrap's info descriptor. A child forked by std's spawn holds it only between fork and exec.
- **Stale entries and pid reuse.** Sindri removes a group from the registry before it reaps the group's leader (as before), so while a slot holds a group id its leader is unreaped and the id cannot belong to another process. The lifeline reads the registry only after Sindri is gone, when nothing removes entries any more. One race remains and is accepted: after Sindri dies, init reaps the leaders; if a whole group has already exited and its id is reused by a new group leader between Sindri's death and the lifeline's SIGKILL, that group would be killed. The window is the lifeline's wake-up (microseconds) and needs the pid space to wrap within it.
- **On a normal exit** the write end closes with Sindri and the lifeline exits. The registry is empty then, unless Sindri exits with children still running on an error path, which the lifeline now kills as well.
- Timeouts (SIGTERM, grace period, SIGKILL) and the bwrap path are unchanged; a bwrap group is registered as before, so the lifeline's SIGKILL only repeats what `--die-with-parent` does.

## Alternatives rejected

- Forking at start-up, as the issue proposed, or mapping the registry at start-up and forking lazily: 0.3 ms or 0.05 to 0.1 ms on every command, including those that start no child (above).
- A kqueue `EVFILT_PROC` / `NOTE_EXIT` helper on macOS: it still needs a helper process, covers only macOS, and Linux without bwrap would need a second mechanism.
- `PR_SET_PDEATHSIG`: Linux only, `posix_spawn` offers no hook to set it ([2026-12-15-captured-actions-run-in-their-own-session](2026-12-15-captured-actions-run-in-their-own-session.md)), and it kills only the direct child, not its group.
- Re-executing Sindri (or `/bin/sh`) as the helper with `posix_spawn`, which avoids copying a large address space: the unit-test binary has no such entry point (the reason the session decision rejected a wrapper), and the registry would have to travel as messages over the pipe, one write per spawn and per reap, with a pipe that can fill.

## Consequences

- A build that runs an action has one extra resident process, `sindri` in its own session, for the rest of the run. The fork copies Sindri's page tables once, and Sindri takes a copy-on-write fault on each page it writes afterwards that existed at the fork; that cost falls on runs that execute actions.
- Run targets that own the terminal (`sindri run` with a terminal stdin) are not registered and stay in Sindri's group; they still outlive a SIGKILLed Sindri, as before. An action that leaves its group with its own `setsid` still escapes, as [0030](0030-sindri-action-timeouts.md) says, and so does a group past the registry's 256 slots.

## Links

- HM-488, HM-248, HM-247; PR #202, PR #206.
- `apps/sindri/src/engine/process_group.zig` (`enableLifeline`, `ensureLifeline`, `startLifeline`, `lifeline`); `apps/sindri/README.md`, "Timeouts".
