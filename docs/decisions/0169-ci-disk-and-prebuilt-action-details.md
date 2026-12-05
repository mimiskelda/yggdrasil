# 0169. CI cache disk and prebuilt action details

- Status: Accepted
- Date: 2026-12-04

## Context

The CI actions under `.github/actions/` that fill cache disks and publish prebuilt Sindri binaries follow [0004](0004-sindri-prebuilt-binaries.md), [0022](0022-sindri-zig-c-cache-sticky-disk.md), [0062](0062-sindri-toolchains-on-zig-c-cache-disk.md), [0094](0094-rust-checks-and-toolchain-disk.md) and [0156](0156-sindri-zig-c-cache-rolling-disk.md). A few constraints were held only in comments until [0160](0160-no-code-comments.md) removed them.

## Decision

- **Rust disk all or nothing** (`rust-cache.mjs`). Trees are copied onto an empty disk only when the job extracted all three kinds (Rust toolchain, Zig toolchain, crate store), because a disk is written once per key and one filled without a kind would never gain it. Only complete trees count: directories, not links to a disk, with the `.extracted` marker.
- **Trimming read-only trees** (`zig-c-cache.mjs`). Sindri installs toolchains read-only (directories `0555`) and `finish.sh` keeps those modes, so trim makes each directory writable before removing its entries. The disk is a mount point and stays.
- **Zig pin source** (`zig-c-cache.mjs`, `sync-cache.mjs`). The keys read the Zig version from `mise.toml`; `scripts/toolchain-pins.test.ts` keeps it equal to the `WORKSPACE.kdl` toolchain.
- **Wasmtime C API decision** (`setup-sindri/compile-deps.mjs`). It is needed exactly when a selected target compiles a package whose `build.zig` includes `wasmtime.h`, seen as a non-fmt target of that package in the selection's `--output=graph` query; `zig fmt` rules read sources only and do not count. A failed query counts as needed and never fails the job: installing headers that go unused is cheaper than a job that fails for lack of them.
- **Hash release retention** (`sindri-prebuilt.mjs`). Pruning deletes every draft hash release, because the launcher cannot download draft assets and a draft would hold the tag name a new hash release needs. A hash release is created with its files in one `gh release create`, so gh publishes it only after uploading them. Every gh call names the repository explicitly.
- **Recording prebuilt.json** (`sindri-prebuilt.mjs`). The commit is pushed to the release PR branch only as a fast-forward of the planned head, never forced; a branch that moved is left alone and the next run records again. The commit's git identity is set through the environment (`GIT_AUTHOR_*`, `GIT_COMMITTER_*`), which takes precedence over any configured or inherited identity.
- **Publishing prebuilt binaries** (`sindri-prebuilt.mjs`). A missing `prebuilt.json`, one that records another tag or not every platform, or a hash release that is missing or incomplete is a warning, not a failure: the release ships without prebuilt binaries and the launcher compiles Sindri instead. Once the binaries are downloaded, the sha256 of each binary and the digest its sidecar records must equal `prebuilt.json`, or the publish fails before anything is copied to `sindri-v<version>`. The hash release stays; retention keeps it while main's `prebuilt.json` names it.

## Alternatives rejected

- Force-pushing the record commit: rationale not recorded; a moved branch is left for the next run instead.

## Consequences

- A release without prebuilt binaries is possible; users on it compile Sindri.

## Links

- `.github/actions/rust-cache/`, `.github/actions/zig-c-cache/`, `.github/actions/sync-cache/`, `.github/actions/setup-sindri/`, `.github/actions/sindri-prebuilt/`
- `.github/actions/setup-sindri/AGENTS.md`, `apps/sindri/README.md` (Prebuilt binaries), issue #868
