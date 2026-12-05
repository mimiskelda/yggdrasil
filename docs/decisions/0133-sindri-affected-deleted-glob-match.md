# 0133. Sindri `--affected` matches a deleted file against the `srcs` globs as written

- Status: Accepted
- Date: 2026-12-02

## Context

`--affected` attributes a changed file to the targets whose `srcs` list it, and a deleted file that no `srcs` lists to every target of its owner package. `srcs` globs are expanded against the current tree, so a deleted file is in no expanded `srcs`. A same-package glob is covered by the owner-package fallback; a glob that reaches into other packages (a root target with `glob "stacks/*/*/*"`, [decision 0121](0121-sindri-retire-behavioural-tags.md)) is not, so deleting only such a file selected nothing (recorded as a consequence of 0121; [#610](https://github.com/mimiskelda/hoddmimir/issues/610)). `--affected` must stay parse-only.

## Decision

- The loader keeps each `srcs` `glob` node as written (its patterns and excludes, from the resolved `select` branch) on the parsed target (`Target.src_globs`, a `glob_match.Glob`), beside the expanded `srcs`.
- `affected.directlyAffected` matches every deleted path, relative to each target's package, against those globs: a target is directly affected when a pattern matches, no exclude does, and no directory on the way is one expansion never enters (`node_modules`, `sindri-out`). This is in addition to the literal `srcs` match and the owner-package fallback, which are unchanged.
- Only deletions are matched: an added or edited file is in the tree, so the expanded `srcs` already list it. A rename is a delete plus an add, each side handled as such.

## Alternatives rejected

- Expanding the globs against the base commit (`git ls-tree`): a second tree walk or a git call per glob, when the patterns alone decide whether a path was matched.
- Replacing the owner-package fallback with glob matching: the fallback also covers files a target reads without listing them; narrowing it is a separate change.

## Consequences

- Parsing copies each `srcs` glob's patterns and excludes into the package arena; matching costs nothing when no file was deleted, and one pattern match per deleted file and glob otherwise.
- A deleted file a glob excluded does not select the globbing target (it may still select its owner package's targets through the fallback).

## Links

- Issue [#610](https://github.com/mimiskelda/hoddmimir/issues/610)
- `apps/sindri/src/loader/build_file.zig`, `apps/sindri/src/loader/glob_match.zig`, `apps/sindri/src/engine/affected.zig`
- `apps/sindri/README.md`, "Affected targets"
