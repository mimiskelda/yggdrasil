# 0219. Publishing the rules archive

- Status: Accepted
- Date: 2026-12-05

## Context

[0148](0148-sindri-rules-from-a-pinned-archive.md) lets a workspace pin a rules archive by URL and sha256, and says what the archive holds and how it is named. It left the build and the publishing to hoddmimir issue #791, which moved here with Sindri (hoddmimir decision 0217, hoddmimir issue #1022). Three things it did not settle: how the content hash frames a file's mode (0148 names the mode, but `RulesContextHasher` frames none), how the publishing job compiles every rule when no Sindri command does (0142 rejected prefetching every rule in a build), and how that job may write to the remote cache when release jobs use none ([0084](0084-draupnir-cache-in-ci.md)).

## Decision

**Building.** `//libs/roc/build-rules:archive` is a genrule (toolchains `bun` and `zig`) that runs `libs/roc/build-rules/rules-archive.ts pack`. The script selects the files 0148 lists, builds `platform/targets/wasm32/host.wasm` with the launcher's exact `zig build-obj` flags, and writes the tar and the gzip framing itself: entries sorted at the archive root, ustar headers with mtime 0, owner 0:0, mode 0644 or 0755 (from the executable bit) and no user or group names, then a gzip header with no name, time or OS, around Bun's raw deflate at level 9. It also writes the content hash it computed, so the pipeline can check that the plan and the build agree.

**The content hash** (0148, point 9) is the sha256 of these frames, where `lp(x)` is the length of `x` as a u64 little-endian followed by `x`:

- `recipe\0`, `lp("sindri-rules-package-v1")`;
- for each packaged source in byte order of its path (everything in the archive except `host.wasm`): `file\0`, `lp(path)`, `lp(mode)` with the mode as four octal digits (`0644` or `0755`), `lp(contents)`;
- `host\0`, `lp("platform/host.zig")`, `lp(host.zig contents)`, `lp(zig version)`.

The plan job reads the Zig version from `mise.toml`; the genrule reads `zig version` from the `WORKSPACE.kdl` toolchain. `scripts/toolchain-pins.test.ts` keeps them equal, and the upload step fails if the two hashes differ.

**Byte identity of the host object.** The archive's `host.wasm` must equal the one the launcher builds in this repository, or the archive's compile keys would differ from the local tree's. `consumer.test.ts` compares the two, and the publishing job compares the archive's object with the one its own `./sindri` call built before it uploads anything.

**Compiling every rule.** `sindri build --all-rules` adds every rule in the rules root (each top-level `<name>.roc` file; `platform/` holds modules, not rules) to the rule compile phase, and allows an empty selection. With no pattern it compiles every rule, through the remote cache when one is set, and builds nothing. It is opt-in; ordinary builds still compile only the rules they use (0142). The publishing job runs it with `--rules-dir` set to the extracted archive, so what it compiles is the archive a consumer extracts. It runs in a store of its own, since a rule the archive build already compiled locally would be a local hit and never uploaded. A second run in another fresh store, with uploads off, must then build no rule, or the job fails before it publishes; so does a missing token. Sindri drops a failed upload silently, and a published hash is never warmed again.

**Pipeline** (`pipeline-release.yaml`, after `release-please`, on every push to main):

- `rules-plan` (Bun only) computes main's rules content hash, decides whether the prerelease `sindri-rules-<hash>` already has the archive and its `.sha256`, and prunes all but the five newest `sindri-rules-*` prereleases and main's (as [0004](0004-sindri-prebuilt-binaries.md) does for `sindri-prebuilt-*`).
- `rules-build` runs only when that prerelease is missing or incomplete: it builds the archive, checks the host object, compiles every rule from the extracted archive into the remote cache, then creates the prerelease. It waits for `sindri-hash-upload`, so a Sindri change merged in the same push is fetched prebuilt instead of compiled.
- `rules-publish` runs when release-please released `libs/roc/build-rules` and `verify` passed. It downloads the hash release's archive, checks it against its sidecar, and attaches both files to `build-rules-v<version>`. It never builds; the release commit changes only the changelog and version, which are not packaged, so its hash is the one main already published.

**The remote cache exception to 0084.** Only the step that compiles rules gets `DRAUPNIR_TOKEN_CI_MAIN` (instance `yggdrasil`), through step-level environment. The archive is built before it, without the remote cache, so a poisoned cache entry cannot reach the published bytes. What the step writes are compiled rules, which a consumer would otherwise compile itself from the same sources; [0141](0141-sindri-compiled-rules-in-the-remote-cache.md) already trusts the same instance's writers for them.

## Alternatives rejected

- **Host `tar` and `gzip` in the genrule:** BSD tar on macOS and GNU tar on Linux take different flags for the same normalisation, and gzip implementations differ in their header and output.
- **Copying the launcher's `host.wasm` into the archive:** it is git-ignored and not a source, so a hermetic action cannot read it. Building it in the action and comparing is the check the issue asked for.
- **Compiling every rule by building a fixture with one target per rule:** every rule would need valid attributes and inputs, and a new rule would need a new target.
- **A separate `sindri rules compile` command:** it would repeat the rule engine's setup (store, remote cache, rules root, context digest) that `build` already does.
- **Using `RulesContextHasher` unchanged as the content hash:** it frames no mode, and an executable bit changes a script's action key, so two archives differing only in a mode must not share a name.
- **Publishing on every push without a plan job:** it would run Zig and Roc on every merge, against the CI cost rule.

## Consequences

- A Roc version bump changes compile keys but not the content hash, so it does not republish or recompile. Consumers on the new Roc compile once, until the next rules change publishes again.
- The release pipeline gains three jobs; on a push that changes no packaged file only the one-minute `rules-plan` runs.
- `sindri build --all-rules` is a Sindri feature like any other; nothing in it is specific to GitHub or Draupnir.
- Precompiled Wasm inside the archive (0148's follow-on) is still not done.

## Links

- hoddmimir issues #786 (epic), #791 (this work), #1022 (moved here); [0148](0148-sindri-rules-from-a-pinned-archive.md), [0084](0084-draupnir-cache-in-ci.md), [0141](0141-sindri-compiled-rules-in-the-remote-cache.md), [0142](0142-sindri-prefetch-compiled-rules.md), [0004](0004-sindri-prebuilt-binaries.md).
- `libs/roc/build-rules/rules-archive.ts`, `.github/actions/sindri-rules/sindri-rules.mjs`, `.github/workflows/pipeline-release.yaml`.
