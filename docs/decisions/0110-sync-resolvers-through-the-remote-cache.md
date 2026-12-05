# 0110. `sync` builds its resolvers through the remote cache, together, from the Zig cache seed

- Status: Accepted
- Date: 2026-12-02

## Context

`./sindri sync --check` took 57 to 189 s in the CI checks job (mean 124 s over 18 `on-pull-request.yaml` runs, #515). The sync work itself takes about 0.5 s. The rest was the two resolver modules, `//libs/zig/sync-typescript:wasm` and `//libs/zig/sync-rust:wasm`, each a cold `zig build -Doptimize=ReleaseSmall`, built one after the other.

- **The disk never helped.** The sticky disk of [0042](0042-sindri-sync-resolver-disk.md) was empty in 18 of 18 runs. Its key changes with most Sindri commits, and only the backstop or the release PR fills it.
- **No remote cache.** `sync` built the modules with no remote configuration and rejected the remote flags. 0042 rejected the remote cache only because CI could not reach Draupnir; [0084](0084-draupnir-cache-in-ci.md) has since changed that.
- **One build at a time.** `sync` built each resolver's label when it reached that resolver, so the two builds ran in sequence.
- **No seed.** Each build started from an empty Zig cache. That is the roughly 50 s per action that [0098](0098-cached-zig-test-actions.md) measured for `zig_test` and removed with a Zig cache seed.
- **The toolchain download is not the cost.** A local or remote action-cache hit never installs the toolchain (`scheduler.zig`, `executeOne`). In CI a miss takes Zig from the Rust toolchain disk ([0094](0094-rust-checks-and-toolchain-disk.md)).

## Decision

- **Remote cache.** `sync` takes `build`'s remote cache configuration: `--remote-cache`, `--no-remote-cache-upload`, `--remote-cache-transport`, `--remote-cache-max-upload`, `--remote-instance-name` and the `SINDRI_REMOTE_CACHE*` variables. In CI the modules are Draupnir hits like the other actions. An unreachable cache gives one warning and a local build, as it does for `build`. `--remote-executor`, `--remote-platform`, `--download-outputs` and `--ci` stay rejected.
- **One scheduler run.** `sync` first builds every resolver label, in one scheduler run, so the modules build concurrently. Then it runs the resolvers. `BuildSummary.root_outputs` gives each root's outputs, so a module is found by its label rather than its package.
- **Seeded.** Each `:wasm` genrule depends on `//libs/zig/curl:zig-cache` and unpacks the seed into its global Zig cache before `zig build`. The seed is already a remote hit for the Zig tests, and the module's key changes with it, as theirs does.
- **Profiled.** `SINDRI_PROFILE`, `SINDRI_PROFILE_JSON` and `--trace` cover the resolver build, and the trace has a `sync` span around the whole run (#523).
- **The disk is retired by platform.** Retiring the disk (`.github/actions/sync-cache`, the fill step in `reusable-ci.yaml`, `on-sync-resolver-change.yaml`) and [0061](0061-sync-resolver-disk-filled-on-main.md) is left to the platform project, which owns the workflows. Until then the disk misses as before and costs only its mount.

### Measurements

The local runs were on darwin arm64 while other workers were building, at a load average of 18 to 125, so the numbers are noisy. The action cache was cold in every run. The toolchains and rules were warm, except in the first row.

| Run | `sync --check` |
| --- | --- |
| Before, fresh worktree (toolchain download, rule compiles) | 235 s |
| Before, sequential builds | 261 s, 233 s |
| Concurrent builds, unseeded | 186 s, 169 s, 103 s, 102 s (execute) |
| Concurrent builds, seeded (seed built) | 14.5 s, 12.1 s, 7.6 s (execute) |
| Unchanged resolvers (local hits) | about 0.5 s |

- **Seed cost.** Building the seed itself took 176 s under the same load. A cold machine pays it once, shared with every Zig test, and CI gets it from Draupnir.
- **CI** (Linux x64, 4 vCPU; before: 57 to 189 s, mean 124 s):
  - First run with the new keys (run 46902605323): 91 s. The seed was a remote hit, the two seeded builds ran concurrently for 86 s, and the results were uploaded.
  - Unchanged resolvers (run 46905693829): **6 s**, with 3 remote hits, 1.4 s of execute and 4.2 s of rule compiles (rules are not cached across CI jobs, #521).

## Alternatives rejected

- **Keep the disk and fix its key or fill policy:** a key covering everything the action reads still changes with most Sindri commits. Sindri already computes the exact key, and Draupnir is filled by every trusted run.
- **Build the modules lazily, but on threads:** two pipeline runs at once would share the local CAS and the rule caches without coordination. One scheduler run already parallelizes and caps jobs.
- **A Debug build of the module:** 0042 measured it as no faster.
- **Avoid the Zig toolchain download:** hits never install it, and a miss needs it.
- **Ship the modules as release assets:** rejected in 0042, and the remote cache gives the same result without a release step.

## Consequences

- A `zig` pin bump or a curl change rebuilds the seed, and with it both resolver modules, once per platform.
- A machine without the seed (a fresh local worktree) builds the seed before the resolvers. The Zig tests need the seed anyway.
- A resolver or `libs/zig/kdl` change misses in CI and builds in seconds from the seeded cache, not minutes.
- `sync` with an invalid `SINDRI_REMOTE_CACHE` URL now fails, as `build` does. Before, it ignored the variable.

## Links

- #518, #515, #523; decisions [0042](0042-sindri-sync-resolver-disk.md) (superseded), [0061](0061-sync-resolver-disk-filled-on-main.md), [0084](0084-draupnir-cache-in-ci.md), [0098](0098-cached-zig-test-actions.md).
- `apps/sindri/src/cli/main.zig` (`runSync`, `ResolverBuilder`), `apps/sindri/src/engine/sync_runner.zig`, `libs/zig/sync-typescript/BUILD.kdl`, `libs/zig/sync-rust/BUILD.kdl`.
