# Sindri's tests run on Linux arm64 on main only

- Status: Accepted
- Date: 2026-12-07

## Context

Since [2026-12-07-ci-runs-actions-under-bwrap](2026-12-07-ci-runs-actions-under-bwrap.md), Linux CI runs every Sindri action under `bwrap` and fails on a fallback (`SINDRI_REQUIRE_SANDBOX=1`, set by `setup-sindri`). Only `ubuntu-24.04` ran `//apps/sindri:test`, though. On `ubuntu-24.04-arm` only the release pipeline's native build ran, so the nested bwrap test ("SandboxExecutor runs actions under bwrap on Linux") and the rest of Sindri's tests ran on arm64 once, by hand, in an arm64 `ubuntu:24.04` container (hoddmimir issue 1069).

## Decision

Decided by the owner, 2026-12-07: an arm64 Linux job runs on `main` only, never on branch pushes, like the macOS toolchain job ([0231](0231-macos-toolchain-job-on-main-only.md)).

- **The job.** `reusable-linux-arm64-sindri.yaml` runs on `ubuntu-24.04-arm`, a free GitHub-hosted runner. `setup-sindri` installs the pinned arm64 `bubblewrap` package (its sha256 is in the action), loads the AppArmor profile, probes `bwrap --unshare-net`, and sets `SINDRI_REQUIRE_SANDBOX=1`; the job checks the variable is set and runs `./sindri test //apps/sindri:test`. A fallback to unsandboxed actions fails the run, and the nested bwrap test fails instead of skipping, because Sindri sets `SINDRI_SANDBOX=bwrap` in the actions it sandboxes.
- **On main, every push.** `on-push-main.yaml` calls it beside the checks, the macOS job and the release pipeline. `on-pull-request.yaml` does not, so `Required checks` neither waits for it nor fails for it, and branch checks keep their runners and their time.
- **A failure opens an issue.** `linux-arm64-sindri-report` runs when the job fails or is cancelled and comments on the open issue titled "Sindri tests fail on Linux arm64 on main", or opens it, naming the commit and the run; the same mechanism as `macos-toolchains-report`, with the job's `GITHUB_TOKEN` and `issues: write`.
- **No host Wasmtime unless the launcher compiles.** `//apps/sindri:test` links the pinned `wasmtime` toolchain (`toolchain_options "wasmtime-prefix=wasmtime"`), not `/usr/local`, so the job leaves `compile-deps` at `auto`: `setup-sindri` installs the Wasmtime C API only when no prebuilt or cached launcher binary is ready.
- **Fast through the existing caches.** The job uses `sindri-compile-cache` like the checks job: the launcher binary in the launcher's default directory ([2026-12-07-sindri-launcher-cache-in-default-directory](2026-12-07-sindri-launcher-cache-in-default-directory.md)) keyed by OS, architecture and the launcher's source hash, and, when no prebuilt or cached binary is ready, Zig's caches keyed by OS, architecture and CPU. It passes the `main` Draupnir token, so `//apps/sindri:test` comes from the remote cache when its inputs are unchanged. Its action key includes the pinned Zig toolchain's digest, which differs per platform, so an x64 result never stands in for arm64. A push that changes Sindri's sources or toolchains runs the tests on arm64; one that does not costs the setup, which still installs and probes `bwrap` on the current runner image.
- **CPU keys on arm64.** The Zig cache key named the CPU by `/proc/cpuinfo`'s `model name`, which arm64 kernels do not print, so every arm64 CPU shared one key. It now falls back to the `CPU implementer`, `architecture`, `variant`, `part` and `revision` lines, and a runner that names none restores and saves no Zig cache, with a warning, rather than share one key with every CPU.

## Alternatives rejected

- **On every branch push:** the runners are free, but each push would wait for an arm64 runner and a cold `//apps/sindri:test`, and the owner wants branch checks no slower. The arm64-specific code paths are few (the pinned `bubblewrap` package, the toolchain downloads for `aarch64`); `main` is enough to catch them.
- **In the release pipeline, before the native build:** it would gate releases rather than report on `main`, run only when a release is cut, and add its time to every release.
- **Uncached, like the macOS job's filtered run:** the macOS job runs uncached to exercise the real toolchain installs. Here the point is Sindri's tests on arm64 under `bwrap`; with unchanged inputs the result cannot change except through the runner, and setup already probes `bwrap` there. Running the full suite on every push would cost several minutes for nothing.
- **A matrix entry in the checks job:** `reusable-ci.yaml` also serves branches, and a matrix would make `Required checks` depend on it.

## Consequences

- An arm64 regression in Sindri can reach `main`; the issue on `main` is the backstop, and a fix is a new pull request.
- The first run on `main` fills the launcher, Zig and remote caches and takes longest.
- The job was proved before merging by a temporary `push` trigger on its own branch (with the branch Draupnir token, which cannot upload), removed before the merge. Two green runs: the pinned arm64 `bubblewrap` installed in about 1.1 s with no `apt-get` fallback, the AppArmor profile loaded, and `//apps/sindri:test` passed 667 of 670 tests (3 skipped, none of them the bwrap test). With no binary ready, the launcher compiled Sindri and the run took 8 minutes; with the arm64 prebuilt binary, and without the host Wasmtime C API, 6 minutes, nearly all of it the uncached test action, which a `main` run with unchanged inputs takes from the remote cache.

## Links

- hoddmimir issue 1069.
- `.github/workflows/reusable-linux-arm64-sindri.yaml`, `.github/workflows/on-push-main.yaml`, `.github/actions/sindri-compile-cache/action.yml`, `.github/actions/setup-sindri/action.yml`.
