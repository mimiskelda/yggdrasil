# Sindri's source directories form layers

- Status: Accepted
- Date: 2026-12-09

## Context

An automated review of `apps/sindri` (tracker issue HM-213) found that 15 production files across `src/cas/`, `src/rule_host/` and `src/engine/` formed one strongly connected import component, and that five pairs of source directories imported each other (`loader`/`engine`, `cas`/`engine`, `cas`/`remote`, `rule_host`/`engine`, `remote`/`engine`). Recomputing the graph on `main` confirmed all of it. The loops came from a few shared pieces that lived in the wrong directory: `engine/diagnostic.zig`, `engine/ir.zig`, `ArtifactRegistry` in `engine/scheduler.zig`, the action key in `cas/action_cache.zig` (which made `cas` import `engine/ir.zig`), the read-only tree helpers in `engine/externals.zig` (reached from `cas/store_dir.zig` through a function-body `@import`), and `remote/curl_pool.zig` (imported by `cas/fetch.zig`).

## Decision

Production code under `apps/sindri/src` imports only downwards through these layers, lowest first:

1. `diagnostic/` (error messages), `depset/`, `http/` (`curl_pool.zig`): import no other source directory.
2. `loader/`: imports `diagnostic/`.
3. `cas/`: imports `loader/` and `http/`.
4. `ir/` (`ir.zig`, `action_key.zig`, `artifact_registry.zig`): imports `cas/`, `loader/` and `depset/`.
5. `rule_host/`: imports the layers above.
6. `engine/` and `remote/`, then `cli/`.

Pieces were moved, not rewritten: `engine/diagnostic.zig` to `diagnostic/`, `engine/ir.zig` to `ir/`, `ArtifactRegistry` to `ir/artifact_registry.zig`, `computeActionDigest` and `computeActionDigestWithToolchains` to `ir/action_key.zig`, `seal`, `makeChildrenReadOnly` and `deleteTreeForce` to `cas/read_only_tree.zig` (`engine/externals.zig` re-exports them), and `remote/curl_pool.zig` to `http/`. Every import is a top-level `const`; a function-body `@import` that reaches across directories is not used to hide a dependency. End-to-end tests (`*_e2e_test.zig`, `rule_host/e2e_test.zig`) may import any layer.

## Alternatives rejected

- One `model/` (or `core/`) directory for `ir.zig`, `diagnostic.zig`, `ArtifactRegistry`, `Platform` and `ExternalDir`, as the review suggested: `loader/` imports the diagnostics and `model/` would import `loader/` and `cas/`, so it would have traded the old directory loops for `loader`/`model` and `cas`/`model` loops.
- Moving `digest.zig` out of `cas/` instead of moving the action key: it touches most files in the tree for the same result.

## Consequences

- `remote/` and `engine/` still import each other: `remote/executor.zig` and `remote/caching_executor.zig` implement the `Executor` interface of `engine/executor.zig` and use `engine/toolchains.zig` (`Mount`, `Platform`, the remote launcher), `engine/events.zig` and, in a test only, `engine/execution_platform.zig`. Splitting the interface and those types out of `engine/` is a larger change left to a follow-up.
- Within `engine/`, `externals.zig` and `package_store.zig` still import each other; that is inside one layer.
- No check enforces the layers yet; review catches a new upward import.

## Links

- Tracker issues HM-213 (this change) and HM-212 (separating pure cores from I/O in `toolchains.zig`, `scheduler.zig` and others).
- `apps/sindri/README.md`, "Architecture".
