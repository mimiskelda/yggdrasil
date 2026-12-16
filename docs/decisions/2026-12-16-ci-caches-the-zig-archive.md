# CI caches the Zig toolchain archive

- Status: Accepted
- Date: 2026-12-16
- Supersedes: [0218](0218-ci-on-github-hosted-runners.md) (its rejection of `actions/cache` for the toolchains, as far as the Zig archive goes)

## Context

0218 dropped the toolchain disk and rejected caching the toolchains with `actions/cache`, because restoring an extracted toolchain costs about as much as extracting it. That assumed the download was cheap. It is not for Zig: ziglang.org served `zig-aarch64-macos-0.17.1.tar.xz` (54 MB) at 148 KB/s, 365 s for one download, while the 12.7 MB Wasmtime archive came from GitHub in 0.4 s.

Sindri installs a toolchain on first use. When every action is a remote cache hit, the first use is a run step, so the run step waits for the download. On the macOS toolchain job (HM-508) that was the 5 to 10.5 minutes that Zig's step timings do not account for: in run 49886849525 the process sampler shows Sindri sleeping, with no child process, from 19:52:18 (both actions printed as cached) until it spawned `zig build test` at 19:54:59. In run 48679796659 (HM-505), every target that needs Zig (both Zig test run steps, `:native`, `:native-debug`, the next test action) waited until 484 s of the `test` invocation.

## Decision

`.github/actions/toolchain-archives` restores each named toolchain's pinned archive into `.sindri/cas/blobs/<sha256>` from the Actions cache, keyed on the runner platform and the pinned sha256s. Sindri looks a pinned archive up by its sha256 before downloading it (`Fetcher.fetchHttpArchive`), so a restored archive is only extracted. The checks job, the macOS toolchain job and the Linux arm64 Sindri job restore Zig's archive; runs on `main` save it when the cache lacked it.

Only the archive is cached, not the extracted tree: it is the slow part, it is one file per platform (about 50 MB), and the key changes only with the pin.

## Alternatives rejected

- **Pointing `WORKSPACE.kdl` at a community Zig mirror:** Sindri takes one URL per archive, so a volunteer mirror would become the only source, and its speed from GitHub's runners is unmeasured.
- **Caching the extracted toolchain store:** larger (the store holds every toolchain a job installs, Rust's included) for no gain over extracting a restored archive, as 0218 found.
- **Mirror URLs with fallback in Sindri:** a product change for what a CI cache solves; it can follow if local builds suffer the same.

## Consequences

- The first `main` run after a Zig pin changes downloads the archive once and saves it; branches read `main`'s entry.
- Other jobs that install Zig (the benchmark, release builds) still download it; adding the action there is a one-step change.
- The remote cache no longer hides a slow toolchain behind a cached action only to stall the run step that needs it.

## Links

- HM-508, HM-505; runs 49886849525 (`macos-toolchains-profile-1/processes.log`) and 48679796659 (`sindri-trace-1`).
