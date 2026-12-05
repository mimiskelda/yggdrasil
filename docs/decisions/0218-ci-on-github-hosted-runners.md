# 0218. CI runs on GitHub-hosted runners, with no sticky disks

- Status: Accepted
- Date: 2026-12-05

## Context

Sindri moved here from hoddmimir as a fresh snapshot (hoddmimir decision 0217). In hoddmimir every CI job ran on Blacksmith runners, and three Blacksmith sticky disks kept state between runs: Zig's C-dependency caches and the extracted Zig toolchain ([0022](0022-sindri-zig-c-cache-sticky-disk.md), [0062](0062-sindri-toolchains-on-zig-c-cache-disk.md), [0156](0156-sindri-zig-c-cache-rolling-disk.md)), the `sync` resolver module ([0042](0042-sindri-sync-resolver-disk.md), [0061](0061-sync-resolver-disk-filled-on-main.md)), and the Rust and Zig toolchains with the crate stores ([0094](0094-rust-checks-and-toolchain-disk.md)). This repository is public, and the owner moved Sindri here so that its CI runs on GitHub's free runners for public repositories.

## Decision

Agreed with the owner, 2026-12-05:

- Every job runs on a GitHub-hosted runner: `ubuntu-24.04` for x64 Linux, `ubuntu-24.04-arm` for arm64 Linux and `macos-15` for macOS. Nothing runs on Blacksmith or on a self-hosted runner.
- No sticky disks. The Zig C-dependency cache and the toolchain disk are dropped, not replaced: a tar-restored Zig cache never hits on Zig 0.17.1 (0022), and restoring the toolchains by tar costs about as much as extracting them and would take most of the 10 GB Actions cache (0094).
- The `sync` resolver module is restored with `actions/cache` (`.github/actions/sync-cache`), because it is small and is copied into the CAS rather than read in place. Only runs on `main` save it, since another branch's cache is not readable from `main`. `on-sync-resolver-change.yaml` is gone.
- The Draupnir remote cache stays, through this repository's own `DRAUPNIR_TOKEN_CI_MAIN` and `DRAUPNIR_TOKEN_CI_PR`.
- The benchmark gate ([0023](0023-sindri-benchmark-gate.md)) runs on `ubuntu-24.04`. Its thresholds were tuned on a Blacksmith runner and are tuned again on this one.

## Alternatives rejected

- **Keeping Blacksmith** (owner): saving its cost is the reason for the move.
- **Self-hosted runners:** a public repository's workflows would run on them.
- **`actions/cache` for the Zig and toolchain disks:** see above; neither would save time.

## Consequences

- A cold release build compiles Sindri's C dependencies every time: about 90 s more on x64 and 180 s more on arm64 (measured in 0062).
- Linux jobs download and extract the Zig and Rust toolchains on each run unless the remote cache already holds the action results.
- This supersedes 0022, 0042's and 0061's sticky disk, 0062, 0094's toolchain disk and 0156. 0094's Rust checks stand.

## Links

- hoddmimir decision 0217 (the port), [0023](0023-sindri-benchmark-gate.md), [0157](0157-sindri-bench-reuse-passed-result.md).
