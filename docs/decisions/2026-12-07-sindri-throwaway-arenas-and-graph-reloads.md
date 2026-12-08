# Sindri frees throwaway parse arenas early and reuses the affected graph

- Status: Accepted
- Date: 2026-12-07

## Context

Hoddmimir issue 682 (audit item 2.17) listed seven proposals, unverified, against hoddmimir's tree. Each was checked against yggdrasil's `main` after the plugin system and the rule overlay landed. Numbers are from darwin arm64 ReleaseFast builds of `main` (base) and this change (head), measured alternately on a busy machine. The fixture is the benchmark's 3,000-target workspace (`apps/sindri/bench/fixture.ts`). For the lockfile cases it also has a `bun_packages` node with a generated `bun.lock` of 20,000 packages (4.8 MB), changed in one version.

## Decision

Kept, because each one measured a gain:

- **`selection.narrowToAffected` uses a scratch arena.** Before, every `git show` output, both sides' lockfile and `package.json` JSON trees, both versions of each changed `BUILD.kdl` and the analysis temporaries went into the selection's arena, which lives until the command ends. A build therefore carried them through the whole build. They now go into a scratch arena that is freed when the function returns. Only what the selection keeps is copied into its arena: the affected labels, the Bun inputs with their strings, and the `WorkspaceInfo` targets. On `build --affected=HEAD //...` with the lockfile change, peak RSS went from 188 MiB to 162 MiB (median of 20 runs each). Wall time and instruction count did not change.
- **`bun_lock.parse` and `cargo_lock.parse` parse into a scratch arena.** Only the fields the install uses are copied into the `Lockfile` arena. That arena lives through the store's parallel downloads and extracts on a cold install. Measured as the arena capacity left after parsing: for the 4.8 MB `bun.lock`, 65 MB before and 12 MB after. For a generated 3,000-crate `Cargo.lock` (1 MB, 8 `dependencies` each), 3.4 MB before and 98 KB after.
- **`query --affected --output=graph|dot` reuses the graph the selection loaded.** Before, it loaded the graph a second time when `--affected` had narrowed the selection by graph. `dot` now reads the preloaded targets, and `writeDot` already prints only the selected set. `graph` takes the dependency closure of the selected labels from the preloaded graph (`ResolvedGraph.subgraph`), sorted and deduplicated exactly as a fresh load. A test checks the output byte for byte against `loadTargetGraphRoots` for several root sets. With a bottom-layer source edit (2,542 affected targets), 40 runs each:
  - `dot`: median 140.9 ms before, 113.8 ms after; 1,919 M instructions before, 1,347 M after.
  - `graph`: median 142.2 ms before, 116.5 ms after; 1,939 M instructions before, 1,375 M after.
  - Peak RSS fell by about 2 to 4 MiB.

  The base and head outputs are identical for `label`, `dot` and `graph`.

## Alternatives rejected

- **`fs.expandGlob` matching without allocating `rel`.** `rel` is freed right after a failed match, with nothing allocated in between. In the package arena that free rolls the bump pointer back, so nothing is retained. A prototype that formats into a stack buffer and duplicates only matches was measured on a 20,000-file tree with one match, best of 15. It took 10.2 to 11.0 ms against 10.8 to 11.1 ms for the current code, with the same arena capacity (31,608 bytes). The walk is bound by system calls.
- **Caching `target_tags.resolveTags` per package.** On a deliberately heavy vocabulary (10 keys, 5 plain tags, 4 `derive` templates, 4 tags per target), resolving 3,000 targets took 1.6 ms in total, about 0.5 µs per target, spread over the loader's threads. The benchmark fixture uses no tags. Caching would split the function's API to save at most a part of that.
- **Memoizing `pipeline.buildDepsetFiles` across targets.** The finding holds: a depset is flattened again for every target that consumes it. A prototype memo keyed by depset id, kept in the build arena, was measured on warm no-op builds of the benchmark fixture, 6 runs each. `depset_files` went from 3.4 to 4.2 ms to 1.6 to 3.4 ms, out of about 60 ms of analysis. Peak RSS rose by up to 1 MiB, because every flattened list stays alive for the whole build instead of being freed per target. That memory grows with transitive depth. The roughly 2 ms gain does not pay for the retention.
