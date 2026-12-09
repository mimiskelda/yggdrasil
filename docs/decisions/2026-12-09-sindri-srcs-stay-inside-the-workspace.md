# Sindri reads a target's sources and plugin-claimed files only from inside the workspace

- Status: Accepted
- Date: 2026-12-09

## Context

A target's `srcs` were joined to its package and ingested into the CAS as given. A path with `..` or a leading `/`, a symlink, or a path under a symlinked directory could resolve to a file outside the workspace; that file was then hashed into the CAS, materialized in action sandboxes and sent to remote caches and executors. `--affected` read the working-tree contents of the files a plugin claims the same way before handing them to the plugin.

## Decision

- Each `srcs` path, joined to its package, must be relative with no empty, `.` or `..` component, and must resolve inside the workspace. Sindri checks the path with `lstat`; only when it is a symlink does it resolve the path with `realpath`. The real path of each directory holding a source is resolved once per run. A source that resolves outside the workspace fails analysis with a message naming the path and the target.
- A symlink that stays inside the workspace (to a file or through a directory) is followed as before.
- `--affected` resolves each file it reads from the working tree for a plugin and refuses one outside the workspace.
- Rule scripts under a configured `rules_dir` are not checked this way: `rules_dir` may lie outside the workspace by design, comes from `WORKSPACE.kdl`, and its tree already rejects symlinks.

## Alternatives rejected

- Rejecting every symlinked source: in-workspace links are used (for example `libs/zig/build-rules/sindri-rule`) and cost nothing to keep.
- A `realpath` per source file: one `lstat` replaces the existing `stat` for every regular file, and a `realpath` per directory is far cheaper than one per file on warm runs.
- Opening sources with `O_NOFOLLOW`: covers only the last component; a symlinked parent directory still escapes ([0135](0135-sindri-sandbox-outputs-and-workspace-paths.md) rejected it for outputs for the same reason).

## Consequences

- A `srcs` entry such as `./a.zig` or `../other/a.zig` now fails analysis; none existed in this repository.
- Glob expansion still lists file symlinks; their targets are checked when they are ingested.

## Links

- `apps/sindri/src/cas/source_cache.zig`, `apps/sindri/src/engine/pipeline.zig`, `apps/sindri/src/engine/selection.zig`
- [0135](0135-sindri-sandbox-outputs-and-workspace-paths.md)
