# A language-neutral filegroup rule

- Status: Accepted
- Date: 2026-12-09

## Context

The root `//:cargo-workspace` target (the root `Cargo.toml`, `Cargo.lock` and `rustfmt.toml`, which every Rust action reads) was declared with `ts_library`, a TypeScript rule, because the build rules had no source group that belongs to no language. `ts_library`, `zig_library`, `zig_binary`, `rust_library` and `go_library` all return `sr.target.sourceGroup`; only their names differ, and each rule kind is its own Wasm module named after its file.

## Decision

- Add `filegroup` (`libs/zig/build-rules/filegroup.zig`), a source group with the same body as the per-language ones: no actions, and `DefaultInfo.files` is `srcs` plus the files of `deps`.
- Use it for workspace-level files of a toolchain that has no library rule of its own: `//:cargo-workspace` becomes a `filegroup`.
- `//:bun-workspace` stays a `ts_library`: its files (`package.json`, `bun.lock`, `bunfig.toml`, `.prettierignore`) are the TypeScript toolchain's own, so the rule's language is right.
- A package's own sources keep their language's rule.

## Alternatives rejected

- Declare `//:cargo-workspace` with `rust_library`: the `rust` sync plugin creates and manages `rust_library` targets for crates, and the workspace files are not a crate.
- One generic source-group rule in place of every per-language one: the rule kind's name carries the language, which the sync plugins select targets by and readers of a `BUILD.kdl` rely on.

## Consequences

- One more rule module in the rules archive, with its own test and parity goldens (`testdata/parity/filegroup/`).
- The `rust` sync plugin's tests that mirror the root `BUILD.kdl` declare `//:cargo-workspace` as a `filegroup`.

## Links

- `libs/zig/build-rules/README.md`, "Rules" and "What a consuming workspace provides".
