# 0004. Sindri prebuilt binaries keyed by source hash

- Status: Accepted
- Date: 2026-11-28

## Context

The `./sindri` launcher compiled Sindri on every machine (#43). After #117, every CI checks job spent about 2 minutes compiling it. Two problems came after #61. A prebuilt binary reached `main` only through a release PR, so any change to Sindri's sources turned prebuilt binaries off for every PR until the next release, which under active development is "most of the time" (#125). Release binaries were also built for the build host's CPU: the sindri-v2.0.0 linux-arm64 binary used SHA3/LRCPC2 instructions and died with SIGILL on Neoverse-N1 runners, and the silent fallback to compiling hid the cause (#121).

## Decision

The source hash is the key everywhere.

- Hash manifest (#43, PR #61): the launcher hashes Sindri's sources, Zig path dependencies, `wasmtime.version` and the Zig pin. The committed `apps/sindri/prebuilt.json` maps that hash to per-platform assets and their sha256. On a hit, the launcher downloads the binary, checks the sha256 and runs `--help`. On a miss it compiles, silently unless `SINDRI_VERBOSE=1`. Both kinds are cached by hash under `~/.cache/sindri/launcher/`, and Wasmtime is linked statically.
- Per release (PR #61): the manifest entry is committed in the release-please PR, "so the release commit carries the version bump, changelog and prebuilt entry". Release assets are copied, never rebuilt.
- Per hash (#125, PR #131): every push to `main` builds linux-x64 and linux-arm64 into a `sindri-prebuilt-<hash>` prerelease. The launcher tries the manifest first, then looks the hash up through the API. Releases copy from the hash release, so no hash and platform pair is built twice. The 5 newest hash releases are kept, plus every hash still needed.
- Baseline CPU (#121, PR #133): builds use `-Dcpu=baseline` with pinned targets (glibc 2.31 on Linux, `aarch64-macos.15.0`). The local fallback is baseline too, "so a cached compiled binary never depends on the CPU of the machine that built it". When a prebuilt binary is rejected, verbose mode now says why.

The reasons for a silent fallback, for static linking and for leaving `prebuilt.json` out of the hash are not recorded.

## Alternatives rejected

- Draft releases as the per-hash store: draft assets cannot be downloaded with a PR's read-only token (#131).
- Per-hash macOS builds: left out for runner cost, and because CI checks run on Linux (#125).
- Building for the host CPU: release binaries must run on every machine of their platform (#133).
- The committed manifest as the only integrity source: hash releases carry their own `.sha256` instead. This relies on assets being written only by the pipeline in the same repository (#131).

## Consequences

- PRs still compile Sindri in the minutes between a Sindri change merging and its hash build finishing. Macs whose sources match no release compile.
- Hash format version 2 (adding `BUILD.kdl` and `zig_compile.roc`) forced one rebuild. The per-hash build and the real arm64 asset were proven only by the next `main` run and release PR.
- The platform floors are now explicit: glibc 2.31 and libcurl 4 on Linux, macOS 15.0.

## Links

- Issues #36, #43, #121, #124, #125; PRs #61, #131, #133
- [`apps/sindri/README.md`](../../apps/sindri/README.md) (Release binary, Prebuilt binaries), the `sindri` launcher script
