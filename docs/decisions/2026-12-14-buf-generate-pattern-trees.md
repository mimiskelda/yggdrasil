# buf_generate routes a language per directory with pattern trees

- Status: Accepted
- Date: 2026-12-14
- Supersedes: [2026-12-12-buf-generate-declared-trees](2026-12-12-buf-generate-declared-trees.md) (only for the new `<lang>/*` trees: there the generator writes no `BUILD.kdl`)

## Context

hoddmimir generates Go into one directory per proto package, `gen/go/<name>-proto/v<N>` (hoddmimir decision "Go from proto: one package per proto package"). With `build-rules-v8.1.0` that needs two hand-kept lists. Each proto package is a `trees "go/<name>-proto=filegroup"` entry, repeated in `buf_generate` and `buf_generate_check`. A missing entry fails with `unexpected generated file`, which does not say what to add. The generator also writes each tree's `BUILD.kdl` as a `filegroup` with no deps and owns every file under `gen/`. So plugin go's `sync` cannot derive `go_library` targets there: generation would delete them and the check would report them. Each Go consumer therefore lists, as `(keep)` deps, every generated package it imports, plus the packages those import. The owner asked for routing that needs neither list and is not specific to Go.

The TypeScript and Lua routers already split their roots per package. But they know their languages: they rewrite imports and write `package.json`, `tsconfig.json` and a `BUILD.kdl` with deps. That cannot be reused for a language whose sync plugin already derives targets and deps from the sources.

## Decision

- **A pattern tree, `<lang>/*`, has no rule.** Each directory the plugins write under `out: <lang>/<dir>` is kept unchanged at `<gen_root>/<lang>/<dir>`. A literal tree `<lang>/<dir>=<rule>` of the same language still takes its own directory. A file directly in `<lang>/` is an error, because no package can hold it.
- **Sync owns the `BUILD.kdl` files there.** The generator writes no `BUILD.kdl` under a pattern tree, and it refuses one from a plugin. A committed `BUILD.kdl` under a pattern tree is left alone, neither rewritten nor removed nor reported, as long as a generated file lies at or below its directory. Once no generated file does (the proto package is gone), the `BUILD.kdl` is stale: generation removes it and the check reports it. Every other committed file is checked exactly as before.
- **`//<gen_root>:tree` depends only on packages the generator writes.** Its deps are now the packages whose `BUILD.kdl` the generator writes, so it names no target the generator cannot know. Its `**` glob already enters subpackages, so the check still reads every committed file, and `--affected` still sees edits and deletions there.
- **An unrouted file names the attribute to change.** The error says that no tree takes the file, and names the `trees` entries to add (`"<lang>/*"` or `"<lang>/<dir>=<rule>"`) and both targets that take them.
- **Not a breaking change.** Existing `trees` entries, the TypeScript and Lua output and `//<gen_root>:tree` for them are byte-identical. hoddmimir's committed `gen/ts`, `gen/lua`, `gen/zig` and `.go` files are unchanged under `go/*`.

## Alternatives rejected

- **A wildcard with a rule, such as `go/*=filegroup`.** It removes the first list but not the second: the router would still write `BUILD.kdl` files that sync cannot extend.
- **Name patterns such as `go/*-proto`.** Nothing needs them yet. A whole language directory is the smallest unit a plugin's `out:` gives.
- **A Go router that writes `go_library` targets with deps.** It would put Go knowledge in the rules (import paths, module paths, Connect subpackages), which the owner ruled out, and duplicate what plugin go's sync does.
- **Keeping every committed `BUILD.kdl` under a pattern tree, even with no generated file below it.** Sync never deletes targets, so a removed proto package would leave a target whose sources are gone.
- **Keeping a `BUILD.kdl` only when generated files share its directory.** That is stricter, but it would delete a `BUILD.kdl` that a sync plugin writes at a package root above its sources.
- **Deps from `//<gen_root>:tree` on the packages sync writes.** The generator does not know their target names, and the glob already covers their files.

## Consequences

- A consumer declares `"<lang>/*"` once and adds the generated directory to that language's sync `include`. A new proto package, or a new import of one, then needs no hand-kept line.
- Moving from literal trees to a pattern tree, the old `BUILD.kdl` at each package root has generated files below it, so it is kept. The consumer deletes those files once, by hand.
- The consumer's visibility rules must let the synced packages depend on what sync derives, such as `//:go-workspace`.

## Links

- [2026-12-12-buf-generate-declared-trees](2026-12-12-buf-generate-declared-trees.md), [0078](0078-buf-generate-gen-tree.md)
- `libs/zig/build-rules/scripts/buf-generate-routing.ts`, `libs/zig/build-rules/scripts/buf-generate.ts`, `libs/zig/sindri-rule/src/buf.zig`, `libs/zig/build-rules/testdata/consumer/`
