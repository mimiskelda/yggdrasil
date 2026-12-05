# 0059. Sindri sync: keep an existing target's `srcs` in line, compared by files, `(keep)` marks what stays

- Status: Accepted
- Date: 2026-11-29

## Context

[Decision 0034](0034-sindri-sync-resolvers.md) had `sindri sync` write a target's `srcs` and `glob`s only when it creates the target, so later source changes stayed manual. #287 asks `sync` to keep them in line too, and left two points open: how a literal `srcs` entry and a `glob` pattern compare with what the resolver derives, and whether an entry the resolver did not derive is kept or removed. The owner settled both in #287 (option (a) of each).

## Decision

1. **The resolver returns the files a target owns (protocol v1, additive).** A target may carry `"files": [path]`, package-relative: every file it owns. With `files`, `sync` manages the `srcs` of an existing target; without it, `srcs` are left alone after creation as before, so a resolver written against 0034 behaves the same. `srcs` and `globs` stay what a created target gets, and they are also what fills a gap.
2. **Compared by files, not text (owner, option (a)).** A `srcs` literal stays if it is one of `files`, and a `glob` pattern stays if it matches at least one. A file no entry covers is added through the first of the resolver's `globs` that matches it (after the last kept pattern), else as a literal (after the last kept literal). Hand-tuned patterns such as `src/*/*.ts` survive as long as they match; only gaps are filled, and a new pattern may overlap a kept one.
3. **An entry the resolver did not derive is removed unless marked `(keep)` (owner, option (a)),** exactly like deps: `srcs (keep)"debs.lock.json"`, `glob (keep)"lua/*.lua"`. A `glob` or `srcs` node left empty goes with it. Any other annotation on a `srcs` entry, a `glob` pattern or either node fails `sync`, as for deps.
4. **The `typescript` resolver** returns, for every library, `files`: its `package.json`, every `tsconfig*.json` in the package (nested ones such as `native/tsconfig.json` included) and every source whose nearest package it is. A source the package's `BUILD.kdl` names as an `entry_point` and the library does not list stays out of the library, as the README already said of `bun_run` scripts. Any other TypeScript that belongs to no library goes in the resolver's `WORKSPACE.kdl` `exclude`.

## Alternatives rejected

- **Compare by text** (owner, option (b)): literals and patterns compared as strings with the resolver's. Simpler, but adoption would rewrite this repository's patterns (`src/*.ts` `src/*/*.ts` to `src/**/*.ts`), and every tuned pattern would need `(keep)`.
- **Only add, never remove** (owner, option (b)): stale entries would stay until removed by hand, unlike deps.
- **`sync` expanding the resolver's `globs` over the files on disk itself**, with no `files` field: it would not know which files a nested package owns, and an older resolver's created-only `srcs` would read as "this target owns nothing".

## Consequences

- A library's non-TypeScript files (`lua/*.lua`, `migrations/*.sql`, HTML, GraphQL schemas, `testdata/**`, scripts in `bin/`) are marked `(keep)` in this repository. The proto generator writes `glob (keep)"*.lua"` in the `gen/lua/*` packages.
- A new TypeScript file under a package is added to its library's `srcs` (and its imports to the deps) by `sync`, so `sync --check` fails until the `BUILD.kdl` is updated.
- Every TypeScript file in scope counts, ignored or not, so build output such as `dist/*.d.ts` is excluded in `WORKSPACE.kdl` (`"**/dist/**"`).
- A `glob` pattern is compared with its `exclude` children applied ([decision 0058](0058-sindri-glob-excludes.md)), and a new pattern never goes into a `glob` that has excludes, since it would inherit them. The `typescript` resolver also leaves a source that a library glob's `exclude` drops out of the library, so a `BUILD.kdl` can keep a file out without the `WORKSPACE.kdl` `exclude`.

## Links

- #287, #276, #275; [decision 0034](0034-sindri-sync-resolvers.md).
- [`apps/sindri/README.md`](../../apps/sindri/README.md#what-sync-edits), `apps/sindri/src/engine/sync.zig`, [`libs/zig/sync-typescript/README.md`](../../libs/zig/sync-typescript/README.md).
