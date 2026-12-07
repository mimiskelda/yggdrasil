# Sindri plugins: one Wasm module per ecosystem, with a sync and a store capability

- Status: Accepted
- Date: 2026-12-07
- Supersedes: [0034](0034-sindri-sync-resolvers.md) (the `sync { resolver ... }` declaration, points 2 and 6), [0222](0222-pinned-sync-resolver-modules.md) (the consuming syntax), [0226](0226-sindri-pin-command.md) (`pin resolver`)

## Context

Sindri's engine parses lock files and fetches their packages for each ecosystem itself (`bun_packages`, `cargo_crates`). Offline Terraform / OpenTofu providers (hoddmimir issue 1058, proposed in [0234](0234-terraform-rules.md)) would have added a third parser, a registry client and a store. The owner chose a plugin mechanism instead (hoddmimir issue 1070): "plugin support makes sense so ecosystem additions doesn't translate into the engine growing". He then asked whether sync resolvers and lock plugins were two plugin systems, and decided "sync + lock should be merged together". The owner approved this design on 2026-12-07, choosing rounds over a recorded resolution and a hard break over a deprecation window ("hardbreak is fine, this is all just dev and only used by me").

Two facts were measured first. OpenTofu 1.13 accepts an unpacked mirror (`<host>/<namespace>/<type>/<version>/<os>_<arch>/`) through `-plugin-dir`, and symlinks it rather than copying it. It also needs the platform's `h1:` hash in the lock when `validate` loads the provider, so checking `zh:` alone is not enough.

## Decision

**One plugin per ecosystem, declared once.** A `plugin` node names a Wasm module (`wasm="<workspace path>"`, `wasm="//label"`, or `url=` and `sha256=`) and lists the capabilities the workspace uses as children:

```kdl
plugin "terraform" url="https://example.com/plugin-terraform.wasm" sha256="<64 lowercase hex>" {
    sync { include "infra/**" }
    store "tf_live" lockfile="infra/live/.terraform.lock.hcl"
}
```

There is one Wasm host and loading path (the CAS and compiled-module cache, as for resolvers), one pin command and one release scheme (`.wasm` plus `.sha256` on a release).

**Capabilities and versions.** A plugin exports `sindri_plugin`, which answers `{"protocol":1,"request":"plugin"}` with `{"protocol":1,"capabilities":{"sync":1,"store":1}}`: one protocol number per capability. Sindri checks a capability before using it, and the error names the plugin, the capability and both numbers. A module that does not export `sindri_plugin` is read as `{"sync":1}`. That is every resolver released before this change, and it costs nothing. Only a missing `sindri_plugin` counts; a module missing `memory` or `sindri_alloc` still fails.

**Sync capability.** This is the resolver protocol v1 of 0034, unchanged, behind `sindri_resolve`. `sync { include ...; exclude ... }` is the old resolver's scope.

**Store capability (store protocol v1), behind `sindri_store`.** A store is a pseudo-toolchain like `cargo_crates`: rules request it by name in `toolchains`, and it is mounted as `$SINDRI_TOOLCHAIN_<NAME>`.
- **Request.** Sindri sends the lock file's text, the execution platform and the round number.
- **Lookups.** The plugin may answer with up to 4 rounds of URLs to fetch (64 per round, at most 1 MiB per body, GET only, http/https). Sindri fetches them with its fetcher's retries and passes back status and body. The plugin stays pure. Bun and Cargo would need no rounds; Terraform needs two (service discovery on the lock's own host, then the provider download endpoint).
- **The store.** The plugin finally returns archives (url, sha256, format, `strip_components`, dest) and small files.
- **Verification stays in the engine.** An archive's sha256 must appear verbatim in the lock file, so a registry response can never introduce a pin. The download is checked before it enters the CAS and again before it is extracted.
- **Check round.** A plugin may ask for one more round. Sindri sends it the listing (path, sha256, executable bit) of the extracted store, and the plugin accepts it or fails the install. This is how Terraform's `h1:` (Go dirhash) stays in the plugin.
- **Path safety.** Destination and file paths must be relative and stay inside the store.

**Keys and operations.**
- A store's key digest is `sha256("sindri-plugin-store-v1", plugin module sha256, store name, lockfile sha256, execution os, execution arch)`. No plugin runs to compute it, and lookup responses are not in it: the lock pins the content.
- It enters an action's key only when the action requests the store. A workspace with no store declared gets no new key and no new code path.
- The store installs lazily, on a cache miss only, through the existing store lock, temp dir, seal and publish.
- `sindri cache gc` is unchanged: stores are `toolchains/<hex>` entries, evicted least recently used first.
- With remote execution the plugin runs on the client and the store is uploaded as a tree, as today.
- For `--affected`, the lock file belongs in the srcs of the targets that read it, as `Cargo.lock` does. A `plugin` node's `sync` child is ignored when deciding whether `WORKSPACE.kdl` changed; its other children are not.
- A store needs its plugin as `url=`/`sha256=` or a workspace file. A `wasm="//label"` plugin cannot serve a store, because the store would have to be built in the middle of a build; that fails with a message saying so.

**Hard break.** The `sync { resolver ... }` block is refused with a message that prints the equivalent `plugin` node, and `sindri pin resolver` is gone. `sindri pin plugin <name> <source> [--from=...]` rewrites `url=`/`sha256=` on a `plugin` node. It also loads the module and prints its capabilities, warning (not failing) when this Sindri does not speak one of them.

**Build rules stay their own system.** They are Roc sources compiled per rule, evaluated per target during analysis, and pinned as a rules archive plus the workspace overlay. They never fetch or read lock files; they share only the Wasm host.

## Alternatives rejected

- **Engine-native `terraform_providers` (a third lock parser and store beside Bun's and Cargo's):** the owner rejected it so that ecosystems stop growing the engine.
- **A pin step outside the engine with a generic archive-set fetcher:** rejected by the owner in favour of the Bun/Cargo precedent of a store the engine verifies and lays out.
- **A checked-in resolution record beside each lock (crate_universe's `Cargo.Bazel.lock`, Buck2's Reindeer output, Bazel's recorded extension facts):** resolution would be fully offline. But it is a second committed file per lock, it needs a `--check` drift gate, and for Bun it would duplicate a thousands-entry lock. Rounds need the network only on a cold install, which downloads anyway. The owner agreed.
- **URL templates declared by the plugin:** Terraform's download URL is not derivable from the lock.
- **Trusting what a plugin returns:** a pure plugin still reads network responses, so the engine accepts only hashes the lock contains.
- **A third plugin system beside rules and resolvers:** the owner merged sync and store.
- **A deprecation window for `sync { resolver }`:** the owner chose a hard break, because the only consumer is his own workspace.
- **Requiring `sindri_plugin` in every module:** inferring `{"sync":1}` costs a few lines, and lets existing resolvers keep loading until they are re-released.

## Consequences

- Every workspace rewrites its `sync` block as `plugin` nodes, and its `pin resolver` tasks as `pin plugin`, at the Sindri release that carries this (hoddmimir issue 1071).
- `libs/zig/sync-<language>` are renamed `plugin-<language>` in a separate change, with release tags `plugin-<language>-v<version>`. The published `sync-*` releases stay; nothing needs to load them under a new Sindri.
- Terraform providers become the first store (hoddmimir issue 1058). Moving `bun_packages` and `cargo_crates` onto plugins comes later, as follow-ups under hoddmimir issue 1049. That forces one cold rebuild of the actions using them, because the key domain changes.

## Links

- hoddmimir issues 1058, 1070, 1071 and 1049.
- [0034](0034-sindri-sync-resolvers.md), [0083](0083-rust-in-sindri.md), [0222](0222-pinned-sync-resolver-modules.md), [0226](0226-sindri-pin-command.md), [0234](0234-terraform-rules.md).
- `apps/sindri/src/loader/workspace.zig`, `apps/sindri/src/engine/plugin.zig`, `apps/sindri/src/engine/plugin_store.zig`, `apps/sindri/src/engine/sync_runner.zig`, `apps/sindri/src/engine/pin.zig`, `apps/sindri/README.md#plugins`.
