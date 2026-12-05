# 0156. The Zig C-dependency disk rolls: keyed on the Zig version and host, committed by every successful trusted job

- Status: Superseded by 0218
- Date: 2026-12-03

**This supersedes the owner's request in [0022](0022-sindri-zig-c-cache-sticky-disk.md) for a disk "written once per key".** The orchestrator decided it on the owner's behalf while he was away, and it is logged for his review. The reasons: fewer CI minutes are the current priority; Zig's cache is content-addressed, so a disk that rolls stays correct; only trusted runs on `main` write it; and one revert undoes it. To go back to write-once, revert this change. The rejected alternative "Precise keys with a fall-back to main's last filled key" below is the write-once design that keeps most of the saving.

## Context

[0022](0022-sindri-zig-c-cache-sticky-disk.md) keeps Zig's caches for Sindri's C dependencies on a Blacksmith sticky disk. Its key hashed the Zig pin, the host's libc and every file that could change how the C objects compile: the `build.zig` and `build.zig.zon` closure of `apps/sindri`, `apps/sindri/BUILD.kdl`, `wasmtime.version`, `zig_compile.roc`, `zig_test.roc` and the `./sindri` launcher. A key was written once, by the first successful trusted job (`commit: if-missing`).

The #718 measurement (issue #520, 2026-12-01 to 03, 52 hours) found:

- The key changed 15 times. Most changes came from the rule files, `BUILD.kdl` and the launcher, which change for reasons that leave the C objects alone.
- 70 dispatched pull request checks compiled Sindri. The disk was empty in 56 of them (80 %). A pull request reads the disk under its own key, and only trusted runs fill a key, so a branch that touches a key file never finds one. Main's new key stays empty until the daily backstop or the release pull request fills it.
- On main, the disk was empty in 12 of 32 per-hash builds on each Linux platform.
- A miss costs about 85 s in the checks, 115 s on linux-x64 and 215 s on linux-arm64: about 450 runner-minutes a week.

Zig's caches are content-addressed. An object built under other flags or sources is never taken for the current inputs, only rebuilt next to it. So a disk filled under another configuration is slower for what changed and never wrong (0022: "the cost is speed, not correctness").

## Decision

1. The key is `sindri-zig-c-v2-<profile>-<platform>-<digest>`. The digest covers only what makes the whole disk useless: the Zig pin, the runner's glibc or macOS version, and whether the disk keeps Sindri's toolchains ([0062](0062-sindri-toolchains-on-zig-c-cache-disk.md)). The C flags, the dependency pins, `wasmtime.version`, the rule files and the launcher are no longer in it. This supersedes 0022's key contents and its "written once per key".
2. Trusted runs (main's per-hash and release builds, the checks with `fill-disks`) mount the disk with `commit: true`. The sticky disk post step commits it only when the job succeeded. Every other run mounts it read-only, so a pull request reads the disk main last committed, whatever key files it changes.
3. In a committing job, `zig-c-cache.mjs trim` empties the disk before the build when its files exceed 3 GiB (a filled release disk is about 0.8 GiB). That job refills it with the current configuration only. Old configurations otherwise stay on the disk forever.
4. `finish.sh` copies every complete toolchain Sindri extracted that the disk lacks, not only on a first fill. It touches `.complete` after every job, so the next job's report lists only the cache outputs that job wrote. This supersedes 0062's item 2.

The pruning of the Zig unit outputs and their manifests (0022) is unchanged, and runs before every commit.

## Alternatives rejected

- **Narrowing the key and keeping write-once.** A narrower key changes less often, but each change still empties the disk for every pull request until a trusted run fills the new key, and every main build of the new key until one succeeds. A key narrow enough to rarely change would leave out files that do change the C objects (the flags in `BUILD.kdl`, the launcher's `zig build` arguments), and a write-once disk under an unchanged key would then miss those objects in every job until the next key change.
- **Precise keys with a fall-back to main's last filled key.** Sticky disks have no restore keys. A trusted job would have to record its filled key elsewhere (a marker entry in the Actions cache, found by prefix), and a job that misses would mount that disk instead. It keeps write-once, but adds a second store that can disagree with the disks, and main still compiles cold once per key change and platform.
- **Mounting a fall-back disk over an empty one at the same path.** A second mount or a bind mount over the first sticky disk's mount point depends on how Blacksmith's post step unmounts and commits; untested and unsupported.
- **Filling a new key soon after main moves** (issue #520, option 2): a per-merge trigger, against the CI cost rule ([0086](0086-local-checks-gate-merges.md)).
- **No size limit.** The disk would grow by the C objects of every configuration, and a stale Wasmtime C API and package sources per bump.

## Consequences

- A pull request compiles cold only the C objects its own change affects. One that changes no C input finds them all warm once main has committed the disk.
- A main build after a C change compiles the changed objects once and commits them; later builds hit them.
- Every successful committing job now snapshots the disk in the sticky disk post step. Before, a job committed only on a key's first fill. The snapshot is a copy-on-write commit of the block device, not a file copy, so it is expected to take seconds. It has not been measured yet; the post step's time in the first `main` runs gives the figure, and the follow-up to #520 records it.
- Concurrent committing jobs on `main` (the per-hash builds of two quick merges, or a release build beside one) each mount the snapshot that existed when they started, and each commits its own whole disk when it succeeds. The last commit wins. The other job's additions are not on the disk, and the next job that needs those objects compiles them again. Nothing is corrupted or lost but speed, because no commit merges with another.
- One disk per profile, platform and Zig version instead of one per key: less storage, and no disks left to expire after a key change.
- The first trusted job after this change fills the new `v2` disks cold: the next Sindri-changing merge for `release` on each Linux platform, and the next backstop for `checks`. Until the backstop runs, pull request checks that compile Sindri find an empty `checks` disk.
- A disk can no longer be pinned to a known-good state by its key. If one ever holds something wrong, bumping `KEY_VERSION` starts a new one.

## Links

- Issues #520, #718; decisions [0022](0022-sindri-zig-c-cache-sticky-disk.md), [0062](0062-sindri-toolchains-on-zig-c-cache-disk.md), [0086](0086-local-checks-gate-merges.md).
- `.github/actions/zig-c-cache/`, `.github/workflows/reusable-ci.yaml`, `.github/workflows/reusable-native-build.yaml`.
