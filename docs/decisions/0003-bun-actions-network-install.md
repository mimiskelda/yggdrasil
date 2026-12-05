# 0003. Bun actions: `bun install --frozen-lockfile` per action with `requires-network`

- Status: Superseded by 0021
- Date: 2026-11-28

## Context

#41 moved the `bun_*` rules from run targets to hermetic, cached actions that use the pinned Bun toolchain. That left open how a sandboxed action gets `node_modules`. #41 held a design checkpoint on dependency installation; only its outcome and the costs quoted in #110 are recorded, not the checkpoint text.

## Decision

Option A, "for now" (#41): actions that need dependencies run `bun install --frozen-lockfile` themselves, and declare a new `requires-network` action property (Bazel's name). As implemented in PR #117:

- Installing is the `install` flag on `Bun.cached_target`. Bun checks each tarball against the sha512 hashes in `bun.lock`, so the action key (sources, manifests, lockfile, toolchain digest) determines `node_modules`.
- On Linux, bwrap keeps the host network only for actions that set `requires-network`, and binds the resolver and CA files read-only. Every other action keeps `--unshare-net`. The property is part of the action key. Only install actions set it; lint and `fmt --check` run offline.

Why A was chosen over B is not recorded beyond B's costs below.

## Alternatives rejected

- Option B, deferred to #110: Sindri reads `bun.lock`, fetches each tarball by integrity into its CAS and gives actions a read-only offline store. Recorded costs: a lockfile parser, about 240 fetches for this repo, and an offline install path "that Bun does not really support today". #110 is to be done when offline workers or the install time per cache miss start to matter.
- A `workspace-manifests` target with a drift test: dropped because `bun install --frozen-lockfile` works with only some workspace packages present, so "there is no list to drift". It was replaced by `//:bun-workspace`, which every package Bun target depends on.

## Consequences

- Every cache miss downloads from cold: about 2 s for small packages, tens of seconds for the Pulumi ones. A cache hit costs nothing.
- REAPI workers need outbound network for install actions.
- Set `requires-network` only where the download is pinned by content; otherwise a cached result could hide a changed download.
- Install stays behind one flag so option B can replace it. Other follow-ups listed in #117: a shared download cache and a macOS `sandbox-exec` profile.

## Links

- Issues #41, #110; PR #117
- [`libs/roc/build-rules/README.md`](../../libs/roc/build-rules/README.md), [`apps/sindri/README.md`](../../apps/sindri/README.md) (Network)
