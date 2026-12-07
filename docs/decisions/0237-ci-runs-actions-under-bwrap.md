# 0237. CI runs Sindri's actions under bwrap, and a fallback fails the job

- Status: Accepted
- Date: 2026-12-07

## Context

GitHub's `ubuntu-24.04` and `ubuntu-24.04-arm` runners ship no `bwrap`, and Ubuntu 24.04 restricts unprivileged user namespaces through AppArmor (`kernel.apparmor_restrict_unprivileged_userns=1`), which stops an installed `bwrap` too. So every Linux CI run exercised only Sindri's unsandboxed fallback ([0233](0233-sindri-probes-bwrap-before-using-it.md)), the bwrap test in `//apps/sindri:test` skipped, and nothing would have noticed if that stayed so (hoddmimir issue 706).

## Decision

- **Install it where every job gets Sindri.** On Linux, `.github/actions/setup-sindri` downloads the pinned `bubblewrap` package for the runner's architecture from Launchpad, checks its sha256, and unpacks only `/usr/bin/bwrap` (its libraries are on the image; `dpkg -i` would run slow triggers). If the download or check fails it warns and falls back to `apt-get update` and `apt-get install`. When the AppArmor restriction is on, it loads a profile that lets `/usr/bin/bwrap`, and nothing else, create user namespaces (`userns,`), Ubuntu's own way of exempting a program. It then runs `bwrap --unshare-net` once, so a runner where bwrap cannot sandbox fails at setup with bwrap's own error.
- **A fallback fails, it does not warn.** Sindri gains `SINDRI_REQUIRE_SANDBOX`: set to anything but empty or `0`, a command that would run actions outside the sandbox (Linux without a usable `bwrap`; macOS always) fails before the first action, with the same reason the fallback warning gives. The check runs when the local executor starts, so it fails even when every action is a cache hit. `setup-sindri` sets it on Linux for the rest of the job.
- **The bwrap test cannot skip silently in CI.** Sindri sets `SINDRI_SANDBOX=bwrap` in every action it runs under bwrap, when the process is spawned, like `ZIG_PROGRESS`, so not in the action key. The bwrap test still skips on Linux without a usable `bwrap`, but fails when it sees that variable: bwrap then demonstrably works on the host, so failing to nest is a bug.
- **Every Linux job, release and benchmark included.** The checks job, the benchmark, the release pipeline's native builds (`ubuntu-24.04`, `ubuntu-24.04-arm`) and its rules and resolver builds all use `setup-sindri`, so they all run sandboxed and all fail on a fallback. The benchmark runs base and head on the same runner with the same `bwrap`, so the two stay comparable; a base without `SINDRI_REQUIRE_SANDBOX` support ignores the variable and still uses bwrap, which it has probed since 0233.
- **No exemptions.** A run of every CI check under bwrap, with an empty cache and no remote cache (the non-affected checks job's commands, in an `ubuntu:24.04` arm64 container), found no action that needed the fallback: no undeclared input, no write outside the sandbox, no network use without `requires-network`. So no action is exempt and there is no per-job opt-out.

## Alternatives rejected

- **`sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0`:** one line, but it lifts the restriction for every program on the runner; the profile exempts only `bwrap`.
- **`apt-get install bubblewrap`:** the image's package lists are stale or absent, so it needs `apt-get update` first. That took 28 s in the first CI run of this change, against a few seconds for the pinned package. It remains the fallback.
- **An assertion step that greps Sindri's output for the fallback warning:** it would sit in each workflow, and break silently when the wording changed. A cached action prints nothing, so the step would also need a probe of its own. The variable is one line in `setup-sindri` and is checked by Sindri.
- **Fail the bwrap test whenever `bwrap` exists but cannot sandbox:** that would break `//apps/sindri:test` on a developer's Ubuntu 24.04 machine with flatpak's `bwrap` and the AppArmor restriction, and on remote workers ([0145](0145-sindri-reapi-worker-contract.md)) that need no `bwrap`.
- **Put the action's sandbox kind in the action key:** results from sandboxed and fallback runs would no longer share cache entries, but nothing writes to CI's remote cache except CI, which now always runs sandboxed.

## Consequences

- Linux CI covers the bwrap sandbox: `--unshare-net`, the read-only host binds and the toolchain mounts at `/sindri/toolchains`. The macOS toolchain job is unchanged (macOS has no sandbox).
- Cost, measured on `ubuntu-24.04` (the setup step logs its own figures on every run):
  - Setup: about 1.5 s to download, check and unpack `bwrap`, and 15 to 20 ms to load the profile. The first attempt, `apt-get update` and `apt-get install`, took 28 s.
  - Each sandboxed action: 2 to 4 ms more than an unsandboxed one (a no-op under `bwrap --unshare-net` with Sindri's binds); Sindri's start-up probe is one such no-op per command.
  - Benchmark, against the last unsandboxed run (pull request 31's, on a runner within 1 ms on `cold-query`): `warm-noop-build`, which runs no action but probes, went from 195 to 203 ms; `rebuild-one-source`, which reruns the changed package's action and its dependents' (`cat | cksum` genrules), from 337 to 467 ms. Both sides of the gate pay it, so the comparison stays fair; a regression in the sandbox path itself now shows in the gate.
  - The checks job and the release builds: the setup seconds plus a few milliseconds per action actually run; most actions are remote cache hits, and the release jobs run few, long actions (compiling Sindri, the Rust and Zig release builds).
- Results in CI's remote cache from before this change came from unsandboxed runs; they are replayed until their keys change. The container run above shows that none of the current actions depends on the fallback.
- The arm64 runner is first exercised by the next release's native build; the pinned arm64 package and the profile are the same as on x64, and the container run was arm64.
- Bumping the bubblewrap package means updating its version and both sha256 sums in `setup-sindri`.
- Another repository that runs Sindri on Linux CI gets the same coverage by installing `bwrap`, allowing it user namespaces where AppArmor restricts them, and setting `SINDRI_REQUIRE_SANDBOX=1`, with a Sindri that has this change.

## Links

- hoddmimir issues 706 and 707
- [0233](0233-sindri-probes-bwrap-before-using-it.md), [0218](0218-ci-on-github-hosted-runners.md), [0102](0102-fixed-toolchain-mount-path.md), [0111](0111-sindri-zig-progress-pipe-handoff.md)
- `.github/actions/setup-sindri/action.yml`, `apps/sindri/src/engine/executor.zig`, `apps/sindri/src/engine/pipeline.zig`
