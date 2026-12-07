# 0233. Sindri probes bwrap before using it, and its test says when it did not run

- Status: Accepted
- Date: 2026-12-07

## Context

On Linux, `SandboxExecutor` ran every action under `bwrap` when one of `/usr/bin/bwrap`, `/bin/bwrap` or `/usr/local/bin/bwrap` existed, and otherwise in its temp-dir sandbox without network isolation, warning once. Two gaps (hoddmimir issue 707):

- A `bwrap` that exists but cannot create a sandbox, as on Ubuntu 24.04 when AppArmor restricts unprivileged user namespaces, or in an unprivileged container, failed every action with bwrap's error instead of falling back.
- The executor tests pass under both paths and capture the fallback warning, so a CI log could not show which one ran. GitHub's `ubuntu-24.04` runners ([0218](0218-ci-on-github-hosted-runners.md)) have no `bwrap`: Sindri's own warning in the checks job says so. Since the move to them, CI has exercised only the fallback.

## Decision

- **Probe once at start.** `SandboxExecutor.init` runs a no-op `/bin/sh -c :` under the found `bwrap` with the same arguments an action gets (`appendBwrapArgs`, network unshared). If it fails, Sindri falls back as if `bwrap` were missing.
- **Say why.** The once-per-run fallback warning names where Sindri looked, or the `bwrap` path with its exit status and stderr.
- **Assert the bwrap path when it can run.** A test runs an action and expects a network namespace other than the test's own (the test itself may already run without network, inside Sindri's sandbox), only the loopback interface in `/proc/net/dev`, a host file outside the sandbox to be unreadable, and no fallback warning. Another test runs two actions without bwrap and expects the fallback warning exactly once. On Linux without a usable `bwrap` it logs the fallback reason with `std.log.warn` and returns `error.SkipZigTest`, so the cached test log shows a skip and its reason rather than a pass. Fake `bwrap` scripts test the probe and the messages on every platform.
- **Leave the runner image alone.** Installing bubblewrap on CI (and whether its user namespaces work there) is hoddmimir issue 706, a CI decision outside this change.

## Alternatives rejected

- **Fail every action when `bwrap` exists but cannot sandbox:** the error appears per action, after work is staged, and a machine that cannot use `bwrap` could not build at all, while a machine without `bwrap` builds with a warning. The two cases now behave the same.
- **Probe lazily, on the first action:** it moves the cost into the action path for no gain; init already runs once per command, and only on Linux with `bwrap` present.
- **Assert the toolchain mount path (`/sindri/toolchains/<name>`) alone:** that shows Sindri chose bwrap's layout, not that the action was isolated; the network and host-file checks do.

## Consequences

- Each Sindri command on Linux with `bwrap` installed spawns one extra short process at start. Without `bwrap` (CI, the benchmark) nothing changes.
- Until hoddmimir issue 706 puts a working `bwrap` on the runner, CI logs the skip of the bwrap test with its reason; the bwrap path is checked only on machines that have it.

## Links

- hoddmimir issues 707 and 706
- [0098](0098-cached-zig-test-actions.md), [0102](0102-fixed-toolchain-mount-path.md), [0218](0218-ci-on-github-hosted-runners.md)
- `apps/sindri/src/engine/executor.zig`
