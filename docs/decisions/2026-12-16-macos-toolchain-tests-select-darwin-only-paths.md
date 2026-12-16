# The macOS toolchain tests also select Sindri's other Darwin-only paths

- Status: Accepted
- Date: 2026-12-16
- Supersedes: [2026-12-15-macos-toolchain-tests-without-the-full-test-action](2026-12-15-macos-toolchain-tests-without-the-full-test-action.md) (its three filters on `//apps/sindri:toolchain-test`)

## Context

Since PR #210 the macOS job runs only `//apps/sindri:toolchain-test`, filtered to `toolchain`, `Sandbox` and `process_group`. A survey of the `builtin.os.tag` branches in `apps/sindri/src` and `libs/zig` (HM-492) found three Darwin-only paths whose checks match no filter:

- `engine/executor.zig` `cloneBlob` (`clonefileat`). Every SandboxExecutor test runs it, but the tests that check what it produces are named `materializeFile …`, and no test checks that the clone succeeds rather than falling back to `copyBlob`.
- `engine/executor.zig` `openCheckedOutput`, which on Darwin keeps the non-blocking probe descriptor as the file. Its race test is named `ingestOutput …`.
- `engine/profile.zig` `peakRssBytes` (`ru_maxrss` is bytes on Darwin, KiB on Linux). Its only test asserted more than 1 MiB, which passes with either unit.

The other Darwin branches are already selected: `process_group` (`spawn_setsid`, `W_NOWAIT`, `TIOCSCTTY`), the no-bwrap fallback and toolchain mounts in `SandboxExecutor`, `F_SETPIPE_SZ` in `progress.openPipe` (reached through the SandboxExecutor `ZIG_PROGRESS` test), `Platform.host`, and curl's Darwin build (reached through a toolchain download test). Branches in `libs/zig` rules and plugins branch on the target triple, not the host, and run in the Linux suites. `cli/main.zig` defaults `--os` to the host and has no matching test.

## Decision

- `:toolchain-test` adds the filters `materializeFile`, `cloneBlob`, `ingestOutput` and `peakRssBytes`: tests named after the function whose Darwin branch they exercise.
- A new test, `cloneBlob clones a store blob with clonefileat on Darwin …`, checks that the clone succeeds, keeps the bytes and gets its own inode, and that it refuses an existing destination. It skips on other systems.
- `peakRssBytes reports this process's resident memory in bytes` touches 64 MiB and asserts the peak is at least that and under 16 GiB, so a unit mistake in either direction fails.

## Alternatives rejected

- **Renaming the tests so that an existing filter matches:** the names would describe the filter rather than the behaviour.
- **One `Darwin` filter, with every such test renamed to contain it:** the same objection, and existing tests would need renaming.
- **Running the full suite on macOS again:** what #210 removed, at 4 to 8 minutes per run.

## Consequences

- The job runs 76 tests instead of 70 (75 run on Linux, where the clone test skips).
- A new Darwin-only branch needs a test whose name a filter matches. That is still a convention, not something CI checks.
- Measuring #210 found a structural wait of 5 to 10.5 minutes in the job, unrelated to these filters. HM-508 holds the evidence. The job now records `ps` every 20 s into its profile artifact (`processes.log`) until HM-508 is fixed.

## Links

- HM-492, HM-508, HM-287; PR #210.
- `apps/sindri/BUILD.kdl`, `apps/sindri/src/engine/executor.zig`, `apps/sindri/src/engine/profile.zig`, `.github/workflows/reusable-macos-toolchains.yaml`.
