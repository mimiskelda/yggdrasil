# Sindri no longer loads git_repo externals

- Status: Accepted
- Date: 2026-12-09
- Supersedes: [2026-12-07-sindri-drop-unreachable-git-repo-fetch](2026-12-07-sindri-drop-unreachable-git-repo-fetch.md) (keeping `git_repo` parsing)

## Context

[2026-12-07-sindri-drop-unreachable-git-repo-fetch](2026-12-07-sindri-drop-unreachable-git-repo-fetch.md) removed the `git_repo` fetcher. It kept `WORKSPACE.kdl` parsing `external { git_repo }`, along with the checks on its name, `url` and `rev`, so that no workspace that loaded would stop loading, and it left removing the node as a separate decision. Since then `externals.resolveRequested` has rejected every rule that requests a `git_repo`, so a declared one does nothing and only keeps `GitRepoSpec`, its parser and a dead branch in every consumer of `ExternalSpec`. An automated review of Sindri reported this (tracker issue HM-237); this repository's `WORKSPACE.kdl` declares no `external` at all.

## Decision

`WORKSPACE.kdl` rejects `external { git_repo "<name>" ... }` at load with an error naming the external and saying that `git_repo` is no longer supported. `GitRepoSpec`, its parser and the `UnsupportedExternal` error are removed, and `WorkspaceConfig.externals` is a list of `HttpArchiveSpec`. `http_archive` externals and the rule protocol's `externals` field stay as they are.

## Alternatives rejected

- Keep parsing `git_repo`: a declaration that can never be used keeps dead code paths and suggests a feature that does not exist.
- Also retire `http_archive` and `RuleInput.externals`: they work and are part of the rule protocol, which rules and plugins outside this repository may rely on; removing them would break that protocol.

## Consequences

A workspace that declares a `git_repo` external fails to load until the declaration is removed. That is a breaking change, so the release notes announce it. Supporting git sources again means designing the node, the checkout and the tree pinning anew.

## Links

- Tracker issue HM-237 (section 7.2 of the automated Sindri review).
