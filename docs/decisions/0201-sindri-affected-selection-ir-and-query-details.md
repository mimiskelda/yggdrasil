# 0201. Sindri affected, selection, IR and query details: change-kind merging, structural diff rules, IR serialization, query set order, arena lifetimes

- Status: Accepted
- Date: 2026-12-04

## Context

The code comments of `apps/sindri/src/engine/` `affected.zig`, `selection.zig`, `graph.zig`, `ir.zig`, `query_graph.zig`, `query_expr.zig` and `query.zig` recorded several choices that neither `apps/sindri/README.md` ("Selecting targets", "Affected targets", "Graph queries") nor an earlier record ([0031](0031-sindri-affected-bun-lockfile.md), [0099](0099-sindri-query-expressions.md), [0121](0121-sindri-retire-behavioural-tags.md), [0133](0133-sindri-affected-deleted-glob-match.md), [0159](0159-sindri-execution-platforms.md)) states. Decision [0160](0160-no-code-comments.md) removes code comments, so they are written down here.

## Decision

1. **Merging change lists** (`affected.mergeChanges`). A path that appears in several lists (committed, staged, unstaged, untracked) keeps one kind: the same kind stays; `deleted` with `added` is `modified`; `deleted` with `modified` is `deleted`, the more conservative outcome, since a deletion widens to the owning package; `added` with `modified` is `added`, since the file is new relative to the base. The first non-null owning package wins.
2. **`BUILD.kdl` structural diff** (`affected.diffBuildFile`). A target's fingerprint hashes the node's name, type annotation, arguments with their annotations, its properties sorted by key with the rightmost duplicate winning (KDL semantics), and its children recursively in order: child order counts. New targets are listed as changed; removed ones are not. A new file lists every target. A parse failure on either side, duplicate target names, or a change to any top-level node that is neither a target nor the `package` block makes every target of the package changed.
3. **A `BUILD.kdl` read as a source.** A target that lists a `BUILD.kdl` in `srcs` (a convention check over many packages) is affected by any edit of it. A `BUILD.kdl` no target lists reaches targets only through its structural diff, never through package ownership.
4. **`WORKSPACE.kdl` structural diff** (`affected.workspaceChangedIgnoringTags`). Top-level node order counts. A missing old file or a parse failure on either side counts as a change.
5. **Candidates outside the graph** (`affected.affectedAmong`). A candidate label absent from the loaded targets is kept only when it is itself directly affected; dependencies absent from the targets are ignored, and the reverse breadth-first walk terminates on cycles.
6. **Rule output JSON** (`ir.zig`). Only a non-default `exec` is written, so output without one serializes as before `exec` existed. Unknown top-level keys (such as `depsets`) are ignored, a missing `actions` key means no actions, and depset references are copied verbatim. Remapping a rule's local depset indices to host ids checks every reference first and fails without modifying anything when one is out of range.
7. **Query sets** (`query_graph.zig`). Sets are bit sets over node indices, and nodes are sorted by label, so iterating a set yields sorted labels. `somepath` breaks ties between shortest paths towards the lexicographically smallest labels, so its result is deterministic.
8. **Arena lifetimes.** Selection deep-copies the git changes, and the Bun input paths it needs from the workspace configuration, into the result's arena, because both are freed when selection returns; the package index slot arenas live only for the indexing step, and selected labels are copied out. The directory walk gives each visit its own arena over the thread-safe general-purpose allocator. A query's graph nodes are backed by the result arena because they keep pointing into the rule declarations. `RuleOutput` mutates its slices in place because its arena owns all of them.

## Alternatives rejected

- None recorded.

## Consequences

- A rule output without `exec` serializes and hashes as it did before `exec` existed.
- Reordering a target's children other than `tags` in `BUILD.kdl` marks it affected; reordering targets does not.

## Links

- Issue #895 (comment removal in these files), epic #882; #986 (drop `ResolvedGraph.root`).
- `apps/sindri/src/engine/affected.zig`, `selection.zig`, `ir.zig`, `query_graph.zig`, `query.zig`.
