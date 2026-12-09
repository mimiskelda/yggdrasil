# The Sindri launcher hashes the sources on every start, with fewer processes

- Status: Accepted
- Date: 2026-12-09

## Context

Every `./sindri` start, `--help` and warm no-op builds included, resolves the tools and hashes Sindri's sources before it can pick a cached binary. A review (tracker issue HM-202) reported three `mise which` calls (`zig` twice, `bun` once) and a hash pipeline that forks per dependency and per package. Measured on darwin-arm64 (hyperfine, a loaded machine, so means are noisy): `./sindri --launcher-hash` took about 187 ms, of which each `mise which` call was about 30 ms and the hash about 65 ms; `mise bin-paths` took about 41 ms. [0118](0118-sindri-bench-launcher-startup-inputs.md) had measured 141 ms of 184 ms for the same step.

## Decision

- The launcher calls mise once: `mise bin-paths`, taking the first listed directory with an executable `zig` and the first with an executable `bun`. Installed tools are listed in mise's precedence order, the same order `mise which` resolves, so the picks are the same. `SINDRI_ZIG` and `SINDRI_BUN` still win, and when both are set mise is not called. `PATH` takes the tools' directories without `dirname`.
- The hash keeps its definition and its value (`sindri-source-hash 4`), so manifests and per-hash releases stay valid. It forks less: dependency directories resolve with `cd -P` in the hash's own subshell instead of a subshell each, one `find` covers every `src/`, and the final digest is cut with parameter expansion.

## Alternatives rejected

- **Caching the hash, keyed on file modification times** (`find -newer` a stamp): a file whose modification time does not move (`cp -p`, `rsync -a`, `tar x`, an edit in the same second on a one-second file system) would keep an old hash, and the launcher would silently run a Sindri built from other sources. Saving about 50 ms is not worth a stale binary.
- **Caching the hash, keyed on git** (`git status --porcelain` of the inputs plus their tree ids at `HEAD`): git handles modification-time races, but the two git calls took about 45 ms here against about 65 ms for the hash, for extra cases (ignored files under `src/`, no git checkout, `assume-unchanged`) to fall back on.
- **Two `mise which` calls** (dropping only the repeated `zig`): keeps `mise which` exactly, but costs about 20 ms more than one `mise bin-paths`.

## Consequences

- With a tool missing from mise, the launcher can take a later `bin-paths` entry that has the same name (a globally configured tool), where `mise which` would have failed and left `PATH` alone. Neither is the pinned tool.
- `scripts/sindri-launcher.test.ts` checks the mise lookup and that mise is asked once; the `launcher-startup` benchmark scenario measures the start.

## Links

- [0118](0118-sindri-bench-launcher-startup-inputs.md), [0036](0036-sindri-launcher-compiles-the-release-binary.md)
- `sindri` (`zig_deps`, `compute_hash`), `scripts/sindri-launcher.test.ts`
