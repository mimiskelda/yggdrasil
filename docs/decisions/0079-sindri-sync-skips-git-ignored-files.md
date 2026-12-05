# 0079. Sindri sync: skip the files the workspace's `.gitignore` files ignore

- Status: Accepted
- Date: 2026-11-30

## Context

Since [decision 0059](0059-sindri-sync-manages-srcs.md), `sindri sync` keeps a target's `srcs` in line with the resolver's `files`, so every file in a resolver's scope counts, including git-ignored build output: a local `bun` build writes `dist/*.d.ts` under each library and makes `sync --check` drift. 0059 worked around it with `exclude "**/dist/**"` in `WORKSPACE.kdl`, which every other kind of build output would need too. #365 asks `sync` to skip ignored files instead.

## Decision

1. **`sync` reads the `.gitignore` files at and below the workspace root itself** (a pure matcher, `apps/sindri/src/loader/gitignore.zig`) while it walks the workspace. A directory a `.gitignore` ignores is not entered, and an ignored file never reaches a resolver, whether or not git tracks it. The rules are gitignore(5)'s: `#` comments, `!` negation, a trailing `/` for directories, a leading or middle `/` anchoring the pattern to its file's directory, `*`, `?`, `[...]`, `**` and `\` escapes; a deeper file's rules override its parents', and the last matching rule wins. As in git, a file inside an ignored directory cannot be re-included.
2. **Only the workspace's own `.gitignore` files count.** `.gitignore` files above the workspace root, `.git/info/exclude` and `core.excludesFile` are not read, so `sync` gives the same answer on every machine and clone, in a worktree, and in a tree exported without `.git`.
3. **This supersedes 0059's consequence** that every TypeScript file in scope counts, ignored or not, and the `"**/dist/**"` exclude in `WORKSPACE.kdl` is removed. Hidden directories, `node_modules` and `sindri-out` are still never entered.

## Alternatives rejected

- **Ask git** (`git ls-files --cached --others --exclude-standard`): exact git semantics with no matcher to maintain, but `sync` would need the `git` binary and a checkout, and a fallback outside one that answers differently; `--exclude-standard` also reads each user's `core.excludesFile` and `.git/info/exclude`, so two machines could disagree on `sync --check`. Spawning git also cannot prune the walk, which already lists the tree.
- **Keep excluding build output in `WORKSPACE.kdl`**: each new kind of output (`coverage/`, `.next/`, generated code) would be a fresh `sync --check` failure until someone adds an exclude that duplicates `.gitignore`.

## Consequences

- A local build never makes `sync --check` drift, as long as its output is git-ignored.
- A tracked file that a `.gitignore` matches is skipped, unlike in git; `git add -f` of such a file needs its `.gitignore` to re-include it (`!path`) for `sync` to see it.
- Each directory `sync` enters costs one extra open of its `.gitignore`; ignored directories (`dist`, `zig-out`, `coverage`) are no longer walked at all.

## Links

- #365, #287; [decision 0059](0059-sindri-sync-manages-srcs.md), [decision 0034](0034-sindri-sync-resolvers.md).
- [`apps/sindri/README.md`](../../apps/sindri/README.md#the-sync-block), `apps/sindri/src/engine/sync_runner.zig`, `apps/sindri/src/loader/gitignore.zig`.
