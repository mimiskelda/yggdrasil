# 0191. Bun and npm build rules: details of `bun_test` paths, `bun_build` outputs, the `bun_deploy` dry-run refusal and the `npm_package` archive

- Status: Accepted
- Date: 2026-12-04

## Context

The `bun_*` and `npm_*` build rules in `libs/roc/build-rules` are described in its README and in decisions [0007](0007-npm-package-actions.md), [0114](0114-sindri-built-in-behaviours.md) and [0126](0126-typed-command-construction.md). A few smaller choices in their implementation were recorded only in code comments, which [0160](0160-no-code-comments.md) removes. This record keeps them; it states only what those comments said.

## Decision

- **`bun_test` passes each of `paths` as `./<path>`** (a path already starting with `/` or `./` is kept as it is), so Bun treats it as a path rather than a test name filter.
- **`bun_build` entry points are package-relative**, and `hermetic #false` always builds in the workspace, uncached; arguments after `--` rebuild in the workspace with them, uncached.
- **`bun_build` derives its outputs.** Bun names the files it writes under `--outdir`, so no argument names them. The default `outs` is each entry point's base name with a `.js` extension (`dir/index.ts` -> `index.js`), which is what Bun writes for entry points in one directory. A target sets `outs` when Bun names its output differently: entry points in several directories, code splitting, assets.
- **`bun_compile` decides whether its action is native from `flags` alone.** It builds for the machine it runs on when there is no `--target` or the target names macOS (`bun-darwin-*`), which no other platform cross-compiles. Arguments after `--` are not seen by the rule.
- **The `bun_deploy` dry-run refusal is a command of its own** (`/bin/sh -c` that fails when `SINDRI_DRY_RUN=1`), rather than a `Script` step, so the run step's script still `exec`s the deploy.
- **`npm_package` packs into an empty directory.** `bun pm pack` names the archive after the version, so the pack step writes into an empty directory and copies the one archive there to its fixed, version-free path.

## Alternatives rejected

- A `Script` step for the `bun_deploy` refusal: the deploy would no longer be `exec`'d.
- Naming `bun_build` outputs with an argument: Bun chooses the names under `--outdir`.

## Consequences

- A `bun_build` target whose entry points live in several directories, or that splits code or emits assets, must list `outs` itself.
- A `--target` given after `--` to a `bun_compile` run does not change whether the action is native.

## Links

- `libs/roc/build-rules/bun_test.roc`, `bun_build.roc`, `bun_compile.roc`, `bun_deploy.roc`, `npm_package.roc`
- #909
