# plugin-typescript

The `typescript` [plugin](../../../apps/sindri/README.md#plugins). It is a Wasm module with two capabilities: `sync` (sync protocol 2), which derives the deps of TypeScript `ts_library` targets, and of the targets that run TypeScript no library owns, from their imports; and `store` (store protocol 3), which turns a `bun.lock` into Bun's package cache ([Store](#store)). It is pure: Sindri reads the files and passes them in, and the plugin has no disk, network, clock or environment. Rationale: [decision 0034](../../../docs/decisions/0034-sindri-sync-resolvers.md), and [decision 0063](../../../docs/decisions/0063-sindri-sync-unowned-typescript.md) for TypeScript no library owns.

```kdl
// WORKSPACE.kdl
plugin "typescript" wasm="//libs/zig/plugin-typescript:wasm" {
    sync {
        include "apps/**" "gen/**" "infra/**" "libs/ts/**" "scripts/**" "stacks/**"
    }
}
```

`include` has to cover every directory an import can reach, `gen/**` and `scripts/**` included. The resolver sees only the files in scope, so an import of a package or file outside it produces no dep.

## Pinning a released module

A workspace without these sources pins the module a release carries instead of building it. Releases of `plugin-typescript` (tags `plugin-typescript-v<version>`, from `2.0.0` on) carry `plugin-typescript.wasm` and `plugin-typescript.wasm.sha256`. Until `1.5.0` the library was `sync-typescript`: its releases `sync-typescript-v1.4.0` and `sync-typescript-v1.5.0` carry `sync-typescript.wasm` and `sync-typescript.wasm.sha256`, earlier ones no assets ([decision 0222](../../../docs/decisions/0222-pinned-sync-resolver-modules.md)); the sha256 is the first word of the `.sha256` asset:

```kdl
// WORKSPACE.kdl
plugin "typescript" url="https://github.com/mimiskelda/yggdrasil/releases/download/plugin-typescript-v<version>/plugin-typescript.wasm" sha256="<sha256>" {
    sync {
        include "apps/**"
    }
}
```

Sindri fetches it into its CAS on first use, checks the sha256 and then works offline ([`sync`](../../../apps/sindri/README.md#sync)).

To move it to another release, run `sindri pin plugin typescript <version> --from='https://github.com/mimiskelda/yggdrasil/releases/download/plugin-typescript-v{}/plugin-typescript.wasm'`: it checks the module against its `.sha256` and rewrites only `url=` and `sha256=` ([Sindri README, Pin](../../../apps/sindri/README.md#pin)).

## What it reads

`package.json`, `BUILD.kdl` and `tsconfig*.json` files, and `.ts`, `.tsx`, `.mts` and `.cts` sources.

## Packages and targets

- **A package** is either of these:
  - a directory with a `package.json`, except a workspace root (one with `workspaces`);
  - a directory whose `BUILD.kdl` has a globbing `ts_library` that owns sources there, such as `scripts/` or `apps/brokkr/guest/`. A `ts_library` that owns no sources in its own directory, such as the aggregate `//gen:tree`, is not a package.
- **One `ts_library` per package.** It is the `ts_library` in that `BUILD.kdl` named after the directory, else the only one that has a `glob`. If there is none, `sync` creates `ts_library "<directory name>"` with `srcs "package.json" "tsconfig*.json"` (every `tsconfig*.json` in the package, `native/tsconfig.json` included) and one glob per extension and top-level subdirectory (`*.ts`, `src/**/*.ts`).
- **`sync` keeps the library's `srcs` in line.** The resolver returns the files the library owns (`package.json`, `tsconfig*.json` and its sources), and `sync` keeps a `srcs` literal that is one of them and a `glob` that matches one, removes other entries, and covers a new file with the glob above (`lib/**/*.ts`), or by name when that glob would also match a source the library does not own (`fetch.ts` next to the `entry_point` `build.ts`). Other files, such as `Pulumi.yaml`, `lua/*.lua` or `testdata/**`, are marked `(keep)`: `srcs (keep)"Pulumi.yaml"`, `glob (keep)"lua/*.lua"`.
- **It provides the package's `package.json` `name`.** For example, `//libs/ts/result:result` provides `@mimiskelda/result`, and `//infra/aws/kms-key:kms-key` provides `@mimiskelda/infra-aws-kms-key`.
- **A source belongs to the nearest package above it.** The exceptions are a file that the package's `BUILD.kdl` names as an `entry_point` (of a `bun_run`, say) and the library does not list, and a file that a library `glob`'s `exclude` drops: neither is the library's. To keep any other TypeScript out of every library (and every target), add it to the resolver's `exclude` in `WORKSPACE.kdl`.
- **A source no library owns** (one of those exceptions, or one with no package above it, such as `apps/sindri/bench/*.ts` or `apps/brokkr/vm-test.ts`) gives its deps to every other target in its directory's `BUILD.kdl` or one above it whose `srcs` (literal or `glob`) or `entry_point` names it, such as `bun_run "bench"` and `bun_test "bench-test"`. The resolver returns those targets with their derived deps, so `sync` manages their deps like a library's: a hand-written one such as `//:bun-workspace` is marked `deps (keep)"//:bun-workspace"`. Their `srcs` stay hand-written. A relative import of a file a library owns, in the same package or not, is a dep on that library. A source no library owns and no target names gets no deps; give it a target (`bun_run "vm-test" { entry_point "vm-test.ts" }`).
- **Other Bun targets are not returned.** `bun_test`, `bun_compile`, `npm_package` and `bun_check` targets that name only library-owned sources depend on the package's library (`:<lib>`), and a `ts_library`'s files include its deps' files, so they get the derived deps transitively. Their deps (`//:bun-workspace`, `:<lib>`) stay hand-written, and `sync` leaves them alone.

## Declared rules and skips

The plugin answers Sindri's `declare` request with the rules it can emit ([decision `2026-12-10-sync-plugins-declare-their-rules`](../../../docs/decisions/2026-12-10-sync-plugins-declare-their-rules.md)):

| Rule | Kind | Default name | When |
|:--|:--|:--|:--|
| `ts_library` | required | the directory name | every package ([above](#packages-and-targets)) |
| `*` (any rule) | existing | | an existing target whose `srcs` or `entry_point` names TypeScript no library owns: the plugin returns it with its derived deps |

A workspace without `ts_library` cannot sync with this plugin. A target the plugin returns under `*` must already be in the `BUILD.kdl`; the plugin never creates one. To stop `sync` from managing the deps of such targets, skip their rule in the plugin's `sync` block:

```kdl
plugin "typescript" wasm="//libs/zig/plugin-typescript:wasm" {
    sync {
        include "apps/**" "libs/ts/**"
        skip "bun_test"
        skip "bun_run" in="apps/sindri/**"
    }
}
```

- `skip "<rule>"` covers the whole scope; `in="<glob>"` covers the package directories it matches (`apps/sindri/**` covers `apps/sindri` itself). The rule is matched against the target's directory, the one whose `BUILD.kdl` holds it.
- The plugin does not return a target of a skipped rule there, so `sync` treats it as hand-written and leaves its `deps` as they are. Nothing is removed.
- `ts_library` cannot be skipped: use `exclude` to keep the plugin out of directories.

## Imports and deps

The scanner tokenizes the source and skips comments, strings, template literals and regular expressions. It is not a full parser. It finds these forms:

- `import … from "x"` and `import "x"`, including `import type`;
- `export … from "x"`, including `export type` and `export * as y`;
- `import("x")` and `typeof import("x")`;
- `require("x")` and `import x = require("x")`.

A specifier that is not a plain string literal (or a template literal without substitutions), such as `` import(`./${name}.ts`) ``, is ignored. Add that dep by hand as `deps (keep)"//pkg:name"`.

| Specifier | Dep |
|:--|:--|
| `@mimiskelda/result`, `@mimiskelda/tracker-proto/v1` | `{"import": "@mimiskelda/result"}`, that is, the package that provides it. The subpath is dropped. |
| `@pulumi/pulumi`, `zod` | `{"import": …}`, which nothing provides, so Sindri skips it. Registry packages come in through `//:bun-workspace` and the lockfile. |
| `node:fs`, `bun:test`, `bun`, `#x`, URLs, absolute paths | none |
| `./x.ts` within the package | none |
| `../../../scripts/stacks.ts`, which leaves the package | the library that owns that file (`//scripts:scripts`). `./x.js` also matches `x.ts`, and `./x` matches `x.ts` or `x/index.ts`. A path outside the workspace, or a file no library lists, adds none. |

## Store

A `store` child of the plugin node turns a `bun.lock` into the tree of Bun's install cache, which rules request by name in `toolchains` and find at `$SINDRI_TOOLCHAIN_<NAME>`. The plugin serves any store name; the workspace names it `bun_packages`:

```kdl
// WORKSPACE.kdl
plugin "typescript" url="…/plugin-typescript.wasm" sha256="<sha256>" {
    store "bun_packages" {
        lockfile "bun.lock"
    }
}
```

This repository builds the plugin from `wasm="//libs/zig/plugin-typescript:wasm"` before the build computes its keys; the nested build that makes it cannot itself use the store ([Store capability](../../../apps/sindri/README.md#store-capability)). It replaces the engine-native `bun_packages` node of earlier Sindri releases ([decision](../../../docs/decisions/2026-12-07-bun-packages-from-the-typescript-plugin.md)).

- **What it reads.** One lock file: a store given more (several paths in its `lockfile` child) fails naming them. `lockfileVersion` 1 or 2 and the `packages` object, trailing commas allowed. Workspace, `link:`, `file:` and `root:` entries are skipped; a git or tarball-URL dependency, a malformed entry, or two entries for the same `<name>@<version>` with different integrity fail the store with the lock's path (`bun.lock: package "x": ...`).
- **Which packages.** Those whose `os` and `cpu` (npm's rules, `!` negations included) match the execution platform, with Sindri's names mapped onto npm's: `macos` is `darwin`, `aarch64` is `arm64`, `x86_64` is `x64`, `linux` is `linux`. Any other os or arch fails the store.
- **What it returns.** One archive per package, in one round with no lookups: the lock's URL, or `https://registry.npmjs.org/<name>/-/<base name>-<version>.tgz` when it has none; the lock's `sha512-` integrity string verbatim; `tar_gz` with the first path component stripped and `normalize` set (regular files only, modes `0644` or `0755`); unpacked into Bun's cache folder name, `<name>@<x.y.z>[-<prerelease hash>][+<BUILD HASH>]@@@1` (Bun's wyhash of the tag, lower and upper hex). The store is published writable (`read_only` false), with no files and no check round.
- **Limits.** Registries configured per scope (`.npmrc`, `bunfig.toml`) and a `registry=` other than npm's are not supported. The layout follows Bun's internal cache format: if a Bun upgrade changes it, installs fail with `--offline: "<name>" is not in the cache`; then update `src/bun_lock.zig`, which changes the plugin module and so the store's key.

## Build and test

```sh
./sindri run //libs/zig/plugin-typescript:test        # unit tests (native)
./sindri build //libs/zig/plugin-typescript:wasm      # the module, sindri-out/libs/zig/plugin-typescript/plugin-typescript.wasm
./sindri run //libs/zig/plugin-typescript:fmt-check
```

- `src/scan.zig`: the import scanner.
- `src/resolve.zig`: packages, targets and deps.
- `src/bun_lock.zig`: the `bun.lock` parser, platform matching and Bun's cache folder names.
- `src/store.zig`: the store protocol.
- `src/root.zig`: the sync protocol (`declare` and `resolve`) and the capabilities.
- `src/wasm.zig`: the exports Sindri calls, through [sindri-plugin](../sindri-plugin/README.md).
