# 0062. Sindri's extracted toolchains on the Zig C-dependency disk for release builds

- Status: Superseded by 0218
- Date: 2026-11-30

## Context

After [0036](0036-sindri-launcher-compiles-the-release-binary.md), `//apps/sindri:native` is a Zig cache hit in the per-hash and release builds, yet `ran //apps/sindri:release-asset` still took 13–16 s on darwin, 14–15 s on linux-x64 and 23–24 s on linux-arm64, against about 2 s locally. Every job starts with an empty `.sindri/`, so the first action that requests the `zig` toolchain downloads the pinned 54 MB `tar.xz` and extracts its 19,500 files (about 420 MB) into `.sindri/toolchains/<digest>`. The `zig` the launcher compiles with comes from mise, so the job already has the same version installed but Sindri does not use it. Measured locally on darwin with Zig's cache warm, `:release-asset` took 1.9 s with the toolchain installed, 10.7 s when it had to be extracted from the cached archive, and 24.5 s when it also had to be downloaded. Issue #314 has the numbers.

## Decision

1. The `zig-c-cache` action takes `sindri-toolchains`. When it is `'true'`, the action creates `sindri-toolchains/` on the disk and links each toolchain directory found there into `.sindri/toolchains/<digest>` before Sindri runs. Sindri finds the `.extracted` marker through the link and installs nothing.
2. On a first fill, `finish.sh` copies every complete toolchain directory that Sindri extracted (with its `.extracted` marker, and not a link) onto the disk with `cp -a`, before it marks the disk complete.
3. `sindri-toolchains` is part of the disk key. A disk is written once per key, so a disk filled without toolchains would never gain them under its old key. The `checks` profile does not set the input and keeps its key.
4. `reusable-native-build.yaml` sets the input for the Linux Sindri builds.

## Alternatives rejected

- **Linking `.sindri/toolchains` itself to the disk:** Sindri fails with `NotDir` when that directory is a symlink. The per-toolchain links work without a Sindri change.
- **Restoring the toolchain from `actions/cache`:** a tar restore of about 420 MB rewrites the same files that extraction does, and new inodes and mtimes make Zig rehash the standard library ([0022](0022-sindri-zig-c-cache-sticky-disk.md)). The sticky disk is a filesystem clone.
- **Pointing Sindri at mise's `zig`:** the toolchain's digest covers the pinned archive's sha256, which Sindri verifies before extracting. Trusting a host install would drop that check.
- **Bumping `KEY_VERSION`:** it would also empty the `checks` disks, and pull requests that compile Sindri would rebuild the C dependencies until the next release pull request refilled them.
- **A separate sticky disk for toolchains:** it adds a second mount and key for the same jobs. The C-dependency key already covers the zig version.

## Consequences

- The first Sindri-changing merge after this change fills new `release` disks on linux-x64 and linux-arm64. That one run compiles the C dependencies cold, about 90 s more on x64 and 180 s more on arm64, judging by main run 46300252580. Later per-hash and release builds skip the download and the extraction.
- Each `release` disk grows by about 420 MB.
- If the `zig` archive's sha256 changes without a version bump, the key stays the same, and Sindri extracts the new digest into `.sindri/toolchains/` in every job, as it did before this change. Correctness never depends on the disk.
- darwin runners have no sticky disk and still install the toolchain in every job.

## Links

- Issue #314; PRs #233 and #279; [0022](0022-sindri-zig-c-cache-sticky-disk.md), [0036](0036-sindri-launcher-compiles-the-release-binary.md).
- `.github/actions/zig-c-cache/`, `.github/workflows/reusable-native-build.yaml`.
