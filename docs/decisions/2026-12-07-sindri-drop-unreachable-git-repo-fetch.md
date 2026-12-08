# Sindri drops the unreachable git_repo fetcher

- Status: Accepted
- Date: 2026-12-07
- Supersedes: [0190](0190-sindri-cas-key-ingest-and-decoder-details.md) (item 2, `git_repo` pinning)

## Context

Hoddmimir issue 685 (the second item of the owner's dead-code audit of `apps/sindri`) found that `Fetcher.fetchGitRepo` and `fetchExternal`, and the `merkle.hashDirectory` and `merkle.ingestDirectory` walkers only they used, have no production caller. `WORKSPACE.kdl` still parses `git_repo` externals and checks their names, `url` and `rev` at load, but `externals.resolveRequested` rejects any rule that requests one ("only http_archive externals can be requested"), so the checkout, tree hashing and ingest that item 2 of 0190 describes never run outside their own tests.

## Decision

Remove `fetchExternal`, `fetchGitRepo` and its git helpers, `FetchStats.git_invocations`, `merkle.hashDirectory`, `merkle.ingestDirectory` and their tests. `git_repo` parsing, its load-time checks and the rejection when a rule requests one stay, so no workspace that loads today stops loading, and no build that runs today changes.

## Alternatives rejected

- Keep the fetcher until `git_repo` externals are wired up: it is untested by any build, and a future `git_repo` would be designed against the store and fetch code of that time (the archive-based rules source rejected a git revision as its source in [0148](0148-sindri-rules-from-a-pinned-archive.md)). The removed code stays in history.
- Also remove `git_repo` from `WORKSPACE.kdl`: a workspace that declares one would then fail to load, a change users would notice. That is a separate decision.

## Consequences

Supporting `git_repo` externals again means writing the checkout and tree pinning anew. The pinning rule of 0190 item 2 (a `tree_sha256` over the checked-out tree without `.git/`, verified before anything is stored) remains the obvious starting point.

## Links

- Hoddmimir issue 685; `apps/sindri/src/cas/fetch.zig`, `apps/sindri/src/cas/merkle.zig`, `apps/sindri/src/engine/externals.zig`.
