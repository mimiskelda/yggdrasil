# A store names its lock files in one lockfile child node

- Status: Accepted
- Date: 2026-12-10
- Supersedes: [2026-12-07-sindri-plugins-sync-and-store](2026-12-07-sindri-plugins-sync-and-store.md) (the `store "<name>" lockfile="<path>"` syntax), [2026-12-09-go-modules-from-a-plugin-store](2026-12-09-go-modules-from-a-plugin-store.md) (its "Several lock files" syntax, `lockfile=` plus `lockfile` children), [2026-12-09-workspace-blocks-validate-alike](2026-12-09-workspace-blocks-validate-alike.md) (its rejection of a children-only `store`)

## Context

A plugin `store` in `WORKSPACE.kdl` named its lock files two ways: the first as the required `lockfile=` property, the rest as `lockfile` child nodes that appended in order (`store "w" lockfile="a/go.sum" { lockfile "b/go.sum" }`). The first file looked special when it was only first in an ordered list, and a store had three spellings for the same list of files. Issue HM-271 records the owner's decision to drop the property for consistency, with no compatibility period.

## Decision

- Every lock file is a string argument of the store's one `lockfile` child node, in order: `store "go_modules" { lockfile "go.work.sum" "app/go.sum" }`.
- A store has exactly one `lockfile` child. A second one fails the load, naming the store; a long list continues the one node across lines. This leaves one way to write any list.
- A store with no `lockfile` child, or an empty one, fails the load naming the store.
- A `lockfile=` property fails the load with an error that names the store and shows the form to write, `store "<name>" { lockfile "<path>" }`. Any other property fails as before.
- Path rules, the duplicate-path error, the unknown-child error, the order the plugin receives and the store protocol are unchanged; the first lock file is still sent as `lockfile` beside `lockfiles`.

## Alternatives rejected

- Keep accepting `lockfile=` with a deprecation warning: the owner asked for no silent acceptance and no deprecation period; every workspace that uses Sindri is updated with a one-line change.
- Allow several `lockfile` nodes per store, appending in order: two ways to write the same list, which is what this change removes.

## Consequences

- Breaking for every `WORKSPACE.kdl` with a store: `store "x" lockfile="a" { lockfile "b" }` becomes `store "x" { lockfile "a" "b" }`. A released Sindri that reads only `lockfile=` cannot load the new form; the `./sindri` launcher runs the Sindri built from the checked-out sources, so this repository needs no release in between.
- Stores and other block nodes such as `sync { include ... }` now read alike: a block with child nodes, not properties.

## Links

- Issue HM-271.
- [`apps/sindri/README.md`](../../apps/sindri/README.md), "Store capability".
- `parsePluginStore` in [`apps/sindri/src/loader/workspace.zig`](../../apps/sindri/src/loader/workspace.zig).
