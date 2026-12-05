# 0063. Sindri sync: TypeScript no library owns gives its deps to the targets that name it

- Status: Accepted
- Date: 2026-11-30

## Context

The `typescript` resolver ([decision 0034](0034-sindri-sync-resolvers.md), [0059](0059-sindri-sync-manages-srcs.md)) derived deps only for `ts_library` targets, so TypeScript outside every library had unchecked imports: `apps/brokkr/vm-test.ts` and `apps/brokkr/agent/vm-test.ts` (no target at all), `apps/sindri/bench/*.ts` (the `srcs` of `bun_run "bench"` and `bun_test "bench-test"`), and scripts only a `bun_run` `entry_point` names, such as `apps/brokkr/guest/build.ts`. Most were in the resolver's `WORKSPACE.kdl` `exclude`. #319 left open whether these get a `ts_library` each or the resolver also returns the Bun targets, and how a resolver would learn a non-library target's `srcs`. The second needed nothing new: the resolver already receives every `BUILD.kdl` in scope and parses `srcs`, `glob`s and `entry_point`s, and the engine accepts any rule kind and leaves `srcs` alone for a target returned without `files`. The owner chose option A in #319.

## Decision

1. **The resolver also returns non-library targets (owner, option A).** A source no library owns gives its deps to every other target in its directory's `BUILD.kdl` or one above it whose `srcs` literal, `glob` (with its `exclude`s) or `entry_point` names it. A relative import of a library's file is a dep on that library, also in the same package (guest `bun_run "build"` gets `:srcs`). Such a target is returned without `files`, so its `srcs` stay hand-written; its deps are managed like a library's, so a hand-written one is marked `(keep)` (`bun_test "bench-test"`: `deps (keep)"//:bun-workspace"`).
2. **TypeScript with no target gets one (owner, option (i)).** `apps/brokkr/BUILD.kdl` and `apps/brokkr/agent/BUILD.kdl` gain an untagged `bun_run "vm-test" { entry_point "vm-test.ts" }`. The `WORKSPACE.kdl` `exclude` keeps only `**/dist/**`; `apps/brokkr/guest/fetch.ts`, no longer excluded, joins the guest library as a literal: the resolver no longer offers a gap-filling glob (`*.ts`) that would also match a source the library leaves out, such as `build.ts`.

## Alternatives rejected

- **A `ts_library` for every such source** (owner, option B): `ts_library "bench"` in `apps/sindri`, and guest scripts in `:srcs` by dropping 0059's "an unlisted `entry_point` is not the library's" rule. The Bun targets' deps on those libraries would stay hand-written and unchecked, a change to a script would make every dependent of its library affected, and a library in `apps/brokkr` for `vm-test.ts` would also take `apps/brokkr/spikes/**/*.ts`.
- **Leaving `vm-test.ts` excluded** (owner, option (ii)) as a known gap.

## Consequences

- Any new script run by a `bun_run`/`bun_test` outside a library has its imports checked by `sync --check` without a convention change.
- A target that names a library-owned source and an unowned one gets the unowned one's deps derived and keeps the rest only with `(keep)`.
- TypeScript that no library owns and no target names, such as `apps/brokkr/spikes/**/*.ts`, still gets no deps.

## Links

- #319, #277, #275, #287; [`libs/zig/sync-typescript/README.md`](../../libs/zig/sync-typescript/README.md).
