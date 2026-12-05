# 0058. Sindri globs skip node_modules/ and directory symlinks, and take excludes

- Status: Accepted
- Date: 2026-11-29

## Context

[Decision 0032](0032-buf-build-rules.md) rejected `glob "**"` for `//gen:tree` because Bun installs `node_modules/` symlinks into the generated packages (a symlink to a directory fails input hashing with `IsDir`), `tsc --build` writes `dist/` there, and Sindri globs neither skipped those directories nor supported excludes. The explicit patterns it used instead missed stray files and needed a new entry for each new vendored upstream directory (#285).

## Decision

- `expandGlob` never enters `node_modules/` or `sindri-out/`, as package discovery and `sindri sync` already do, and never matches a symlink that resolves to a directory. A dangling symlink still matches, so hashing reports it.
- A `glob` node takes `exclude` children: `glob "**" { exclude "*/*/dist/**" }`. Their patterns (same syntax as the glob's) apply to every pattern of that `glob`. Any other child or a property is `InvalidGlob`.
- `gen/BUILD.kdl` globs `**` and excludes what the generator leaves alone (`*/*/dist/**`, `**/*.tsbuildinfo`). Its hand-written deps on the generated packages stay.

## Alternatives rejected

- Skipping only: `dist/` is a real directory, so `gen/` would still need excludes, or `dist/` would have to become unglobbable everywhere.
- Excludes only: every `glob "**"` would repeat `**/node_modules/**`, and directory symlinks outside `node_modules/` would still fail hashing.
- An `exclude=` property: KDL keeps only the last of repeated properties, so several patterns would not fit.

## Consequences

- No glob can select files under `node_modules/` or `sindri-out/`. None in the repository did.
- `sindri sync` writes `glob` nodes only for targets it creates and never touches existing ones, so `exclude` children survive it. The TypeScript resolver (`libs/zig/sync-typescript`) reads them too: an excluded file is not a library's source and adds no deps.
- Generating `//gen:tree` (and its deps) from `buf_generate` itself is left for a follow-up.

## Links

- #285, [0032](0032-buf-build-rules.md), [0034](0034-sindri-sync-resolvers.md)
- `apps/sindri/src/loader/fs.zig`, `apps/sindri/src/loader/build_file.zig`, `gen/BUILD.kdl`
