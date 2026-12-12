# buf_generate keeps declared plugin output trees for other languages

- Status: Accepted
- Date: 2026-12-12

## Context

The packaged Buf generator (`scripts/buf-generate-routing.ts`) knew two staging roots, `ts` and `lua`, and failed with "unexpected generated file" on anything else, so a consuming workspace could not commit generated code in another language without a change here. The first consumer is hoddmimir, which wants generated Zig under `gen/zig/` from `protoc-gen-zig` of Arwalk/zig-protobuf v7.0.0. The owner asked for the general case, not a third hard-coded language. Two facts about that plugin shaped the design: it writes one file per proto package, and those files import each other by relative path across proto packages, which only works when the whole output stays one Zig module; and it is a native program that has to be compiled from a pinned source before `buf generate` can run it, in the workspace and in the offline check action.

## Decision

- **A language is a declared tree.** `buf_generate` and `buf_generate_check` take `trees`, a list of `<lang>/<dir>=<rule>` entries (`"zig/proto=zig_library"`). `<lang>/<dir>` is at once the `out:` of the plugins in `buf.gen.yaml` and the package's place under `gen_root`, so there is no mapping to state. The generator keeps every file of the tree unchanged in `<gen_root>/<lang>/<dir>` and writes that package's `BUILD.kdl`: the header and one `<rule> "<dir>"` target whose `srcs` name every file. The rule kind is the consumer's (`zig_library`, `filegroup`, an overlay rule): the generator only prints it.
- **One dispatch for every staging root.** `routeGenerated` hands each staging file to the router that claims its root: a declared tree first, then `ts`, then `lua`; anything unclaimed is still an error. The TypeScript and Lua routers keep their behaviour, because they do what a tree cannot: split one root into several packages, rewrite imports and write `package.json` and `tsconfig.json`. All routers share the checks on the result: no path generated twice, and no generated path in a place `planSync` leaves alone (`dist/`, `node_modules/`, `*.tsbuildinfo` in a package), which used to be accepted and then never checked.
- **Everything in a tree comes from a plugin.** The generator writes only `BUILD.kdl`. A file the package needs beside the code (for Zig a root file that imports every generated file, `build.zig`, `build.zig.zon`) comes from a second plugin with the same `out:`, which the consumer owns. Such files depend on the list of proto packages, so they are generated output, and the stray-file check stays exact: a committed file no plugin wrote is drift.
- **A plugin a target builds is a declared file.** `plugin_binaries` names workspace-relative files that deps build. `buf.gen.yaml` names the same path as `local:`. The check action has the file as an input and stops with a hint when it is missing; the run target copies it from its run inputs into the workspace (`copy_to_workspace`) before generating. The plugin is built by an ordinary target of the consuming workspace (for Zig a `zig_install` over a `build.zig.zon` that pins the source by URL and hash, with a `zig_cache` seed), so the pin lives there and the Buf rules compile nothing.
- **`//<gen_root>:tree` is unchanged.** It stays a `ts_library` source group over `**` with a dep on every package, trees included. Its two excludes are TypeScript build output; a tree's file that they would hide is refused by the check above instead of being narrowed away.
- **Not a breaking change.** Both attributes are optional, the output for `ts` and `lua` is byte-identical (hoddmimir's `//proto:generate -- --check` and `//proto:generate-check` report no drift with these rules), and no recorded parity golden changes. The one new failure, a generated path under a package's `dist/` or `node_modules/`, was already broken: such a file was written and then neither checked nor removed. The packaged generator also reads the protobuf-es version only when there is `ts` output, so a workspace without it can generate trees.

## Alternatives rejected

- A `zig` branch beside `ts` and `lua`: the next language would need another release of the rules.
- Routing any unknown staging root as a tree without a declaration: a typo in `out:` would create a package silently, and the generator would have to guess the rule kind.
- One package per proto package, as for TypeScript: the Zig files import each other by relative path, and a Zig module cannot import outside its root, so every import would need rewriting per language.
- Files the generator leaves alone inside a tree (hand-written `build.zig`, `root.zig` kept by a declared list): the stray-file check would need exemptions, a missing kept file would go unnoticed, and a hand-written root file drifts when a proto package is added.
- A template directory the generator copies into the tree: a second source of files with its own naming problem (a `BUILD.kdl` there would be a package), when a plugin already is the consumer's way to add generated files.
- The rule writing `build.zig` and `build.zig.zon` from attributes: Zig-specific knowledge in the rules, which is what the request rules out.
- Globs in the tree's `srcs`: the generator knows the exact files, and naming them makes an added or deleted file an edit of the package's `BUILD.kdl`.
- Building the plugin inside the generator, as `build_plugins` does for Bun packages: it would repeat the Zig rules' cache seeding and fetch steps in a script, per language. A target builds it once, cached.
- Putting the plugin's directory on `PATH` instead of copying the file: `buf.gen.yaml` would name a bare program, and the run target and the action would need different lookups.
- Pinning the plugin in the rules archive: a consumer could not choose its version, and the archive would grow a dependency per language.

## Consequences

- A consumer adds a language with `buf.gen.yaml` and two attributes; this repository changes only when a language needs more than its plugins' output kept as one package.
- The copied plugin binary is an untracked file in the workspace, at the path its target declares; the consumer ignores it in Git.
- The check action runs a plugin built for the host, so `buf_generate_check` with `plugin_binaries` is not for a cross build.
- `testdata/consumer` builds a plugin with a `genrule` and keeps its output as the tree `text/notes`, so `consumer.test.ts` covers both attributes through `buf generate`, the check action and the run target.

## Links

- [2026-12-07-consumer-supplied-buf-layout-and-npm-policy](2026-12-07-consumer-supplied-buf-layout-and-npm-policy.md), [0078](0078-buf-generate-gen-tree.md), [0148](0148-sindri-rules-from-a-pinned-archive.md)
- `libs/zig/build-rules/scripts/buf-generate-routing.ts`, `libs/zig/build-rules/scripts/buf-generate.ts`, `libs/zig/sindri-rule/src/buf.zig`, `libs/zig/build-rules/buf_generate.zig`, `libs/zig/build-rules/buf_generate_check.zig`, `libs/zig/build-rules/testdata/consumer/`
