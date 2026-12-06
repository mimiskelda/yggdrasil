# 0222. Pinned sync resolver modules

- Status: Accepted
- Date: 2026-12-06

## Context

`sindri sync` runs a resolver Wasm module per language (`sync-typescript`, `sync-rust`). WORKSPACE.kdl names it with `resolver "<name>" wasm=...`, a workspace-relative file or the label of a target that builds it, so only a workspace holding the resolver sources, or a committed copy of the module, can run `sync`. A consuming repository that installs the released `sindri` binary and pins the rules archive by URL and sha256 ([0148](0148-sindri-rules-from-a-pinned-archive.md), [0219](0219-publishing-the-rules-archive.md)) had to commit both built modules to gate its merges on `sindri sync --check`. Nothing published them: the `sync-typescript` and `sync-rust` releases had no assets.

## Decision

**Consuming.** `resolver` takes either `wasm=` (unchanged) or `url=` and `sha256=` (64 lowercase hex), never both:

```kdl
sync {
    resolver "typescript" url="https://example.com/sync-typescript.wasm" sha256="<sha256 of the module>" {
        include "apps/**"
    }
}
```

The URL names the module itself, not an archive. `sync` fetches it with the fetcher that downloads `http_archive` externals and the rules archive: a blob with that sha256 already in the CAS is used without any network; otherwise the download is retried, checked against the sha256 and committed to the CAS only when it matches. A mismatch fails `sync`, naming the resolver, the URL and both digests, and nothing is cached or rewritten. Once fetched, `sync` works offline. Nothing in it is specific to a host: a URL and a checksum.

**Publishing.** The release pipeline's `resolvers-publish` job runs when release-please released `libs/zig/sync-typescript` or `libs/zig/sync-rust` and `verify` passed. On the release commit it builds `//libs/zig/sync-typescript:wasm` and `//libs/zig/sync-rust:wasm` with the pinned Zig toolchain and no remote cache, twice, each time in a fresh store, and fails unless both builds are byte-identical, so the published sha256 names what the sources build. `.github/actions/sync-resolvers/sync-resolvers.mjs` then checks that the release tag points at the checkout, and attaches `sync-<language>.wasm` and `sync-<language>.wasm.sha256` (`<sha256>  <name>`, as every other sidecar) to `sync-<language>-v<version>`. A rerun on a release that already carries the same module uploads nothing; a release carrying a different module under that name fails the job, which never replaces a published module.

A consumer pins `https://github.com/<owner>/<repo>/releases/download/sync-<language>-v<version>/sync-<language>.wasm` with the sha256 from the `.sha256` asset beside it (the job summary prints both lines).

This repository keeps building its resolvers from source through labels.

## Alternatives rejected

- **Reusing `external { http_archive ... }` through a label:** externals are archives that Sindri extracts into a tool directory for actions; a resolver is one module that `sync` loads into its Wasm host and never runs in an action. Wrapping it in an archive, or teaching externals a raw-file kind and `wasm=` an external reference, adds two indirections for what `rules { http_archive url= sha256= }` already shows is one property pair.
- **A hash prerelease per source hash, as the rules archive has (0219):** that scheme exists so the rules are compiled into the remote cache before a release and so the release commit, whose only changes are unpackaged, need not rebuild. A resolver module has nothing to warm, takes about a minute to build, and is built only when its component is released, so the job builds from the release commit it publishes for. Two fresh builds compared byte for byte stand in for the content hash.
- **`release_asset` and `github_release_asset`:** they stage per-platform native executables (os, arch, ELF and Mach-O checks, mode 0755); a Wasm module is one platform-independent file, and generalising those rules would change and release the build rules for no consumer.
- **Content-hashed asset names on the release:** each `sync-<language>-v<version>` release names one commit, and the consumer pins the sha256 anyway; the version in the URL says which resolver it is.

## Consequences

- A consuming repository drops its committed modules and pins them by URL and sha256; it needs the Sindri release that reads `url=`.
- The existing `sync-typescript` and `sync-rust` releases stay without assets; the next release of each carries its module.
- A resolver build that stops being reproducible (a toolchain or build change) fails the release job instead of publishing.
- A dependency of a resolver (for example `libs/zig/kdl`) that changes without a resolver release does not republish it; the published module is the one its release commit builds.

## Links

- [0148](0148-sindri-rules-from-a-pinned-archive.md), [0219](0219-publishing-the-rules-archive.md), [0160](0160-no-code-comments.md).
- `apps/sindri/src/loader/workspace.zig`, `apps/sindri/src/engine/sync_runner.zig`, `.github/actions/sync-resolvers/sync-resolvers.mjs`, `.github/workflows/pipeline-release.yaml`.
