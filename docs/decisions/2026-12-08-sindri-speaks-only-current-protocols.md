# Sindri speaks only the current protocols

- Status: Accepted
- Date: 2026-12-08
- Supersedes: [2026-12-08-remove-roc-from-sindri](2026-12-08-remove-roc-from-sindri.md) ("Sindri's supported range narrows from 2..4 to 4..4", the "Roc trees fail with a message" point and `sindri pin rules` warning about `.roc` rules), [2026-12-07-sindri-plugins-sync-and-store](2026-12-07-sindri-plugins-sync-and-store.md) (a module without `sindri_plugin` read as `{"sync":1}`, the rejected alternative "Requiring `sindri_plugin` in every module", and the message for the `sync { resolver ... }` block), [2026-12-07-bun-packages-from-the-typescript-plugin](2026-12-07-bun-packages-from-the-typescript-plugin.md) (the message for a `bun_packages` node and `sindri cache gc` deleting `cache/bun-packages`), [2026-12-07-cargo-crates-from-the-rust-plugin](2026-12-07-cargo-crates-from-the-rust-plugin.md) (the message for a `cargo_crates` node), [0121](0121-sindri-retire-behavioural-tags.md) (the message naming what replaced `manual`, `all-packages` and `ci=`)

## Context

Sindri kept code that exists only to accept, detect or explain what older releases used: a rule protocol range, Roc rules detection, plugins without `sindri_plugin` read as sync protocol 1, migration messages for the `sync { resolver ... }` block and the `bun_packages` and `cargo_crates` nodes, hints for retired tags, and deleting a retired store index. The only consumer, hoddmimir, is on the latest of everything (Sindri 5.0.0, build-rules 7.0.1, plugin-typescript 3.0.0, plugin-rust 3.1.0). The owner asked to remove it, hard breaks allowed: "everything old that doesn't support the new stuff is out."

## Decision

- **One rule protocol.** `rule_protocol.supported` is a single version (4). Rules that declare another fail naming both versions and the side to update. A tree without `sindri-rule/src/protocol.zig` fails as declaring no rule protocol; nothing looks for Roc files, and a `.roc` file is not a rule.
- **Every plugin exports `sindri_plugin`.** A module without it fails, naming the plugin and the export. Each capability is still checked against the one version this Sindri speaks.
- **No migration messages for old syntax.** The `sync`, `bun_packages` and `cargo_crates` nodes, and the tags `manual`, `all-packages` and `ci`, get no message of their own. `sindri cache gc` leaves `cache/bun-packages` alone.
- No protocol number or wire format changes.

## Alternatives rejected

- **Keeping the hints for one more release:** the only consumer has already moved past every one of them.

## Consequences

- Sindri's next release is breaking: a plugin module without `sindri_plugin` stops loading, and a Roc rules tree fails as declaring no rule protocol instead of with a Roc message. All released plugins (typescript 3.0.0, rust 3.1.0, terraform 3.1.0) already export `sindri_plugin`.
- A workspace that still has an old node or tag gets the generic error for it, or no error where the parser ignores unknown top-level nodes.

## Links

- `apps/sindri/src/loader/rule_protocol.zig`, `apps/sindri/src/engine/plugin.zig`, `apps/sindri/src/loader/workspace.zig`
