# Captured actions run in their own session, without Sindri's terminal

- Status: Accepted
- Date: 2026-12-15
- Supersedes: [0030](0030-sindri-action-timeouts.md) (which processes get their own process group)

## Context

Sandboxed Linux actions (bwrap) and macOS temp-dir actions ran in Sindri's session, so they inherited its controlling terminal: bwrap's `--dev` provides `/dev/tty`, and where the kernel allows legacy `TIOCSTI` (`dev.tty.legacy_tiocsti=1`) an action could push keystrokes into the developer's shell (HM-247, a follow-up of HM-228). `bwrap --new-session` was not used because it moves the action out of the process group the timeout watchdog signals: bwrap dies on SIGTERM and the action never gets its grace period ([0030](0030-sindri-action-timeouts.md)).

## Decision

- **Every captured action and run step starts a new session** (`setsid` in the child), with or without a limit. The child leads its session and its process group, so the watchdog's target (`-pid`), SIGTERM, the grace period and SIGKILL are unchanged; the session has no controlling terminal, so `/dev/tty` fails with `ENXIO` and `TIOCSTI` has no terminal to reach. "Captured" means stdin is `/dev/null` and stdout and stderr are pipes to Sindri: local actions and the run steps of `sindri test` and `sindri build`.
- **Spawned with `posix_spawnp` and `POSIX_SPAWN_SETSID`** (glibc 2.26, musl, macOS), in `src/engine/process_group.zig`, because `std.process.SpawnOptions` has no `setsid`. The working directory is set with `posix_spawn_file_actions_addchdir_np` (glibc 2.29, macOS 10.15), so the glibc 2.31 floor holds. The inherited descriptor (the `ZIG_PROGRESS` pipe) is kept open by duplicating it to a spare number and back, which clears its close-on-exec flag on every libc; `adddup2(fd, fd)` does so only on newer ones.
- **A captured child without a limit is registered too**, so Sindri's SIGINT, SIGTERM and SIGHUP handler kills its group. It no longer gets the terminal's Ctrl-C itself, as 0030 already accepted for actions with a limit.
- **Run targets that are not captured keep std's spawn** and 0030's rules: in their own group (not session) when they have a limit, in Sindri's group when stdin is a terminal, and the terminal stays theirs (`sindri run`).

## Alternatives rejected

- `bwrap --new-session`: the watchdog's group would hold only the outer bwrap, which dies on SIGTERM without forwarding it ([0030](0030-sindri-action-timeouts.md)). It would also leave macOS temp-dir actions with the terminal.
- Re-executing Sindri as a `setsid` wrapper: one more exec per action, PATH resolution moved into the wrapper, and unit tests run a test binary that has no such entry point.
- Forking by hand (a copy of std's spawn with `setsid` added): more code to keep in step with std than one `posix_spawn` call, and `posix_spawn` is what std already uses on macOS.
- `TIOCNOTTY` in the child: needs a hook between fork and exec that std does not offer.

## Consequences

- An action that leaves its group with its own `setsid` still escapes the watchdog, as 0030 says.
- Tearing the sandbox down when Sindri dies (HM-248, `--die-with-parent`) is unaffected: the action's session is a child of Sindri either way, and Sindri's interrupt handler now reaches every captured child.
- The `waitid` and spawn declarations are written by hand in `process_group.zig`; the pinned std declares `posix_spawn` only for Darwin.

## Links

- HM-247, HM-228; [0030](0030-sindri-action-timeouts.md), [0197](0197-sindri-executor-scheduler-and-process-group-details.md).
- `apps/sindri/src/engine/process_group.zig`; `apps/sindri/README.md`, "Timeouts".
