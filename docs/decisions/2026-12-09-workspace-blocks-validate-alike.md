# WORKSPACE.kdl blocks validate alike and name their fault

- Status: Accepted
- Date: 2026-12-09

## Context

An automated review of Sindri (issue HM-218) found that `WORKSPACE.kdl` blocks followed different rules. `execution` platforms checked `os` and `arch` against Zig's names, while `toolchain` platforms took any string, so a typo such as `os="darwin"` loaded and the toolchain was never found for the host. `external { http_archive }` ignored keys it did not know (a `strip_components=1` was dropped without a word), let a child silently override a property of the same name, and left a malformed `sha256` to fail only at download time. And `rules`, `rules_overlay`, `execution` and `plugin` said what was wrong, while `rules_dir`, `tags`, `affected`, `timeout`, `flaky_attempts`, `visibility`, `toolchain` and `external` failed with only the location and "invalid `<node>` node" that [the unknown-nodes decision](2026-12-09-sindri-rejects-unknown-workspace-nodes.md) added.

## Decision

- A `toolchain` platform's `os` and `arch` are checked against Zig's `std.Target.Os.Tag` and `std.Target.Cpu.Arch`, as `execution` platforms are; one helper serves both.
- `http_archive` takes `url` and `sha256` each exactly once, as a property or a child; any other key, or one given twice, fails the load naming it, and `sha256` must be 64 lowercase hex digits, as for `rules` and `toolchain` archives.
- Every rejection in `WORKSPACE.kdl` says what is wrong, at the location of the top-level node it is in; the generic "invalid `<node>` node" remains only for failures without a message of their own, such as running out of memory.

## Alternatives rejected

- Make `http_archive` take only properties, like `rules { http_archive }`: it breaks every workspace that uses the child form the README shows, for no gain once both forms reject unknown and repeated keys.
- Add `strip_components` to `http_archive`: a new feature, not a consistency fix; no external needs it, and rules address the archive's top-level directory.
- Let a plugin `store` list its lock files only as children (`store "x" { lockfile "a" "b" }`): it adds a second spelling of the same store. `lockfile=` names the store's first lock file, which the Bun lock file handling reads, and children append; the grammar stays as documented.
- Make `allow_deps` take its `to` globs one way only: [0205](0205-sindri-loader-details.md) defines an `allow_deps` rule as every `to=` property and the positional strings after it, and this repository's `WORKSPACE.kdl` relies on it. It now refuses an unknown property, a second `from=` and children.

## Consequences

- A workspace with an unknown toolchain `os`/`arch`, an `http_archive` key other than `url`/`sha256`, a repeated one or a malformed `sha256` stops loading until it is fixed; the release notes mark the change as breaking.
- A new rejection in `workspace.zig` goes through its `reject` helper, which records the message that the node's location is added to.

## Links

- `apps/sindri/src/loader/workspace.zig`, `apps/sindri/README.md` ("External tools", "Toolchains").
