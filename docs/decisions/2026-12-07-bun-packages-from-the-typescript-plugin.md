# Bun packages from the typescript plugin's store

- Status: Accepted
- Date: 2026-12-07
- Supersedes: [0021](0021-bun-offline-package-store.md) (the engine-native `bun_packages` node, its key, `bun_lock.zig`, `bun_store.zig` and the `cache/bun-packages` index; the store's layout and the offline install stay), [0203](0203-sindri-package-store-rules-source-and-sync-details.md) (point 1's Bun package names and point 2's npm platform lists as engine code; both now live in the plugin)

## Context

Sindri parsed `bun.lock` and filled the Bun package store itself ([0021](0021-bun-offline-package-store.md)), so the engine knew npm's lockfile, platform names, tarball quirks and Bun's cache folder names. [`2026-12-07-sindri-plugins-sync-and-store`](2026-12-07-sindri-plugins-sync-and-store.md) gave plugins a `store` capability that turns a lock file into a store without Sindri knowing the ecosystem, and [`2026-12-07-plugin-stores-from-workspace-labels`](2026-12-07-plugin-stores-from-workspace-labels.md) lets a store's plugin be a `wasm="//label"` built before the keys. Moving Bun packages there is hoddmimir issue 1075; Cargo crates follow.

The store protocol 1 could not describe the Bun store: `bun.lock` pins only sha512, npm tarballs need their entries normalized, and the store must keep Bun's modes.

## Decision

- **The store comes from `libs/zig/plugin-typescript`**: `plugin "typescript" wasm="//libs/zig/plugin-typescript:wasm" { sync {...}; store "bun_packages" lockfile="bun.lock" }`. The plugin returns one archive per package for the execution platform, and the tree Sindri builds is the one the engine-native store built, file for file (137 entries for this repository's lock on darwin-arm64, same tree digest). The rules still request `bun_packages`.
- **Store protocol 2**, generic additions only:
  - An archive may be pinned by an SRI `integrity` string (`sha512-<base64>`) instead of `sha256`, because `bun.lock` holds only sha512; the string must appear verbatim in the lock, as a sha256 must.
  - A non-sha256 pin finds its CAS blob through `cache/pins/sha512/<hex>`, a generic index in the store root that replaces `cache/bun-packages`. `sindri cache gc` deletes the old `cache/bun-packages` directory with its contents, so existing stores do not keep dead index files.
  - The archive option `normalize` (regular files only, a later duplicate wins, modes `0644` or `0755`) covers npm tarballs' quirks under a name that does not say npm.
  - The plan option `read_only: false` keeps unpacked modes inside the tree, which Bun's lifecycle scripts need ([0021](0021-bun-offline-package-store.md)); the store root and its marker are still sealed, so readiness checks without the lock keep working ([0203](0203-sindri-package-store-rules-source-and-sync-details.md), point 5).
  - Files may lie inside an archive's dest and replace an unpacked file; Cargo's `.cargo-checksum.json` needs it next.
  - Sindri speaks only protocol 2. A module that offers `store` 1 fails with "update the plugin"; plugin-terraform is re-released at store 2.
- **Hard break.** A `bun_packages` node fails to load, printing the `plugin "typescript"` node with its `store` line to write instead (the same style as the old `sync { resolver ... }` block's error). `registry=` is dropped: no workspace sets it.
- **Downloads.** Store downloads wait longer between attempts and do not retry an HTTP 4xx (hoddmimir issue 1100).
- **`--affected` stays in the engine for now.** The `bun.lock` and root `package.json` diffing of [0031](0031-sindri-affected-bun-lockfile.md) runs for every plugin store whose lock file is named `bun.lock`. Moving it into the plugin needs the module loaded during selection (and, for a label plugin, built) and a new request kind; that is a follow-up.

## Alternatives rejected

- **A per-store options map in `WORKSPACE.kdl`, to keep `registry=`.** No workspace uses another registry, and the map would be a second configuration surface for every store plugin.
- **Keeping both the native and the plugin store.** Two implementations of one layout would drift, and the engine would keep its npm code.
- **sha256-only pins, with a sha512 side table in the plugin.** The lock has no sha256 to check against, so the plugin would have to trust the first download, and the hash-in-lock rule would not hold.

## Consequences

- The store's key domain changes, so the first build after this rebuilds every action that requests `bun_packages` once.
- The engine has no npm or Bun code for the store; `--affected` keeps a small `bun.lock` reader (trailing-comma JSON) in `affected.zig` until the follow-up.
- Changing the store's behaviour means changing the plugin, which changes the module's sha256 and so the store's key.

## Links

- hoddmimir issue 1075, hoddmimir issue 1100
- `libs/zig/plugin-typescript/src/store.zig`, `apps/sindri/src/engine/plugin_store.zig`, `apps/sindri/src/loader/workspace.zig`
- [`apps/sindri/README.md`](../../apps/sindri/README.md) (Store capability), [`libs/zig/plugin-typescript/README.md`](../../libs/zig/plugin-typescript/README.md) (Store)
