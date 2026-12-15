# Query expressions share one package index and one loaded graph

- Status: Accepted
- Date: 2026-12-15

## Context

`sindri query` evaluates an expression by running one target selection per pattern, per `affected(...)` ref and per `owner(...)` file. Each selection walked the workspace for its pattern's packages and parsed every BUILD.kdl in its universe. An `affected(...)` selection then loaded the dependency graph of the whole workspace and freed it. When the expression needed edges, the query loaded the graph a second time, and `--output=graph` loaded it a third time (HM-262, from review finding 1.10 of HM-209).

## Decision

`query.run` creates one `selection.PackageIndex` and passes it to every selection of the expression. A selection without one (`sindri build`, `test`, plain pattern queries) creates its own and behaves as before.

- **Packages.** The index records the packages each walk found and which patterns that walk covered. A selection walks only for a wildcard pattern that no earlier walk covers, and in that case it walks the widest pattern of the expression that contains it. `affected(...)` adds `//...` to the expression's patterns, so an expression with `affected(...)` walks once. Literal packages are still checked with a `stat`, as before. A selection picks its packages from the walked set with the same matching and subtree exclusion that the walk applies.
- **BUILD.kdl index.** Each package is parsed once per expression. Its entries (name, label, rule, resolved tags) and any parse error are copied into the index's arena, and the per-package parse arenas are freed right after each batch, so peak memory stays as it was (`--affected //...` on 2000 packages: 19 MB before and after).
- **Graph.** The graph that the first `affected(...)` selection loads moves into the index, and a later `affected(...)` selection over the same roots reuses it. The query's graph is a `subgraph` of it, and is loaded only when a root is missing from it. `--output=graph` is a `subgraph` of the query's graph (or of the `affected(...)` graph when the expression needed no edges), and is loaded only as a fallback. `ResolvedGraph.subgraph` already produces the same JSON and `parsed_packages` as a fresh load (graph.zig tests), and `runQuery` already relies on it for `--affected`.
- **Git.** `query.run` starts each distinct `affected(...)` ref's `git merge-base`/`diff`/`ls-files` as soon as it has parsed the expression. The selection takes over the future, and the index cancels any future no selection took. Errors are still reported where the selection awaits the future, so the first failing part of the expression is the one reported, as before.

## Alternatives rejected

- One walk over all of an expression's patterns, disjoint ones included: on a synthetic 2000-package workspace, one walk of four disjoint trees took 30-40 ms, while four separate walks took about 25 ms. The walk starts one task per directory in each wave and gets slower than linear as a wave grows (HM-493). Disjoint subtrees are therefore walked separately, as before. No package is walked twice and no BUILD.kdl is parsed twice.
- Keeping the per-package parse arenas for the life of the index: peak RSS of `--affected //...` on 2000 packages went from 23 to 61 MB, and the extra page faults made it slower.
- Walking the expression's widest pattern before its `affected(...)` selection without starting git early: `affected(HEAD) + //libs/...` got slower in wall time (166 to 176 ms), because the walk no longer overlapped the git subprocesses.

## Consequences

Expressions that combine `affected(...)` with patterns or graph functions skip repeated walks, parses and graph loads, and git overlaps all of that work: 15-28% faster in wall time and 10-30% less CPU on this repository and on the synthetic workspace (numbers in the pull request). Expressions of only disjoint patterns cost the same as before. `query.Result.index` reports walks, parsed packages and graph loads, which the tests assert. These numbers are not part of the JSON output.

## Links

- HM-262, HM-209 (review finding 1.10), HM-493
- `apps/sindri/src/engine/selection.zig` (`PackageIndex`), `apps/sindri/src/engine/query.zig` (`run`, `Result.labelGraph`)
