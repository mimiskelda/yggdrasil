# 0207. Sindri CLI, depset, benchmark harness and build script details: short-flag typos, one resolver build, acyclic depsets, the fixture's rules link and environment, library test module

- Status: Accepted
- Date: 2026-12-04

## Context

The code comments of `apps/sindri/src/cli/main.zig`, `apps/sindri/src/depset/depset.zig`, `apps/sindri/bench/*.ts` and `apps/sindri/build.zig` recorded several choices that neither `apps/sindri/README.md` ("Selecting targets", "Benchmarks", "Benchmark gate", "Linking Wasmtime", "CPU profiles", "Remote cache") nor an earlier record ([0023](0023-sindri-benchmark-gate.md), [0071](0071-sindri-bench-wall-time-noise.md), [0118](0118-sindri-bench-launcher-startup-inputs.md), [0138](0138-sindri-bench-paired-runs.md), [0187](0187-sync-resolver-implementation-details.md)) states. Decision [0160](0160-no-code-comments.md) removes code comments, so they are written down here.

## Decision

1. **Exclusion patterns and short flags** (`isExclusionPattern` in `src/cli/main.zig`). An argument is an exclusion pattern only when it is `-` followed by something that starts a pattern (`//`, `:`, a path segment, `*`, `...`) and is at least three characters long. A two-character argument such as `-x` is left to flag parsing, so a typo of a short flag stays an error instead of becoming an exclusion.
2. **Building `sync` resolvers** (`src/cli/main.zig`). The resolvers' `wasm=//pkg:name` targets are built in one scheduler run, so they build concurrently and through the same remote cache as `build`.
3. **Depsets are acyclic by construction** (`src/depset/depset.zig`). Creating a node is O(|direct| + |transitive|) and never flattens its transitive inputs. Every transitive `DepsetId` a node references must already exist (`id < count()`), so the graph cannot hold a cycle. Flattening happens only when a caller asks for it (`DepsetStore.flatten`); it uses an explicit stack rather than recursion, so deep graphs cannot overflow it, and visited sets on both `DepsetId` (diamonds stay O(V + E)) and `ArtifactId` (deduplicated output).
4. **The fixture's rules link** (`rulesLink` in `bench/fixture.ts`). The fixture's `WORKSPACE.kdl` names a workspace-relative `rules_dir`, which the harness makes a symlink to the repository's `libs/roc/build-rules`. A rules directory outside the workspace would make `--affected` count every target as affected.
5. **The fixture's environment** (`bench/main.ts`). The harness drops every `SINDRI_REMOTE_*` variable: a remote cache hit would time the network and Draupnir, not Sindri. The store stays in the fixture's `.sindri/`, which the cold scenarios delete; a machine-wide store would keep them warm. It also drops every `GIT_*` variable, since an inherited `GIT_DIR`, `GIT_INDEX_FILE` or `GIT_WORK_TREE` would point the fixture's git commands at another repository, and excludes the scenarios' build outputs from git so `--affected` does not walk them as untracked files on every run.
6. **`warm-test-select` proves no counter** (`bench/scenarios.ts`). Its `expectNonZero` is empty: a base binary that selects tests by evaluating every rule reports other counters than one that reads the declarations, and both must pass.
7. **The library tests' module** (`build.zig`). The library tests get their own module, which imports the embedded `sindri sync` test resolver (a wasm32 guest), so the release binary never builds that fixture.

## Alternatives rejected

- None recorded.

## Consequences

- An unknown short flag fails as a flag error rather than silently excluding nothing.
- A benchmark run never reads or writes a remote cache, whatever the shell exports.

## Links

- Issue #905 (comment removal in these files), epic #882.
- `apps/sindri/src/cli/main.zig`, `apps/sindri/src/depset/depset.zig`, `apps/sindri/bench/fixture.ts`, `apps/sindri/bench/main.ts`, `apps/sindri/bench/scenarios.ts`, `apps/sindri/build.zig`.
