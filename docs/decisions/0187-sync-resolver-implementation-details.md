# 0187. Sync resolvers: implementation details the code relies on

- Status: Accepted
- Date: 2026-12-04

## Context

Decision 0160 removes code comments. Several comments in `libs/zig/sync-rust` and `libs/zig/sync-typescript` recorded choices and constraints that the code cannot show and that no decision record or README held. The resolvers' READMEs and decisions 0034, 0063 and 0083 already hold the rest (what a package or crate is, which files a target owns, which deps it gets, the lockfile check listing every member's files, `rust_deps` targets never being created, the import scanner not being a full parser).

## Decision

- **kdl by source file.** Each resolver's `build.zig` imports `libs/zig/kdl/src/root.zig` as a module rather than depending on the kdl package, because `//libs/zig/kdl:lib` stages only `src/root.zig`: kdl's `build.zig` is absent when the `:wasm` genrule builds in a sandbox.
- **Sindri's glob semantics.** Each resolver's `src/glob.zig` matches with the semantics of Sindri's `src/loader/glob_match.zig`, so a target's `glob` patterns select the same files in `sync` as when Sindri expands them.
- **No frees in the Wasm exports.** Sindri instantiates the module afresh for each call, so `sindri_alloc` and `sindri_resolve` never free memory.
- **The TOML parser.** `sync-rust`'s `src/toml.zig` parses `Cargo.toml` manifests. It keeps integers, floats and date-times as their source text, and is lenient where TOML 1.1 relaxes 1.0: inline tables may span lines and end with a trailing comma, and `\e` is an escape. It never frees what it allocates piece by piece, so callers pass an arena or another allocator reclaimed in bulk (the Wasm module's memory goes with its instance). It rejects arrays and inline tables nested more than 64 deep, and closes a finished inline table iteratively, because a dotted key can be arbitrarily long.
- **Import scanner recovery.** `sync-typescript`'s `src/scan.zig` ends a quoted string at a newline, so an unterminated one (an apostrophe in JSX text) swallows only the rest of its line, and ends a regular expression at a newline, so a division misread as a regular expression costs at most the rest of its line.
- **The `sync-rust` sync test.** `sync.test.ts` builds `//libs/zig/sync-rust:wasm` itself, because a non-hermetic target's deps are not copied out to `sindri-out`. Sindri runs the test with only `PATH`, `HOME`, `TMPDIR` and `BUN_*` set, so the test sets `MISE_TRUSTED_CONFIG_PATHS` to the repository root again for the nested launcher's mise (CI trusts it the same way).

## Alternatives rejected

- A recursive close of inline tables: a dotted key can be arbitrarily long.
- Depending on the kdl package from `build.zig`: its `build.zig` is not staged in the sandbox.
- Otherwise none recorded (rationale not recorded).

## Consequences

- A change to Sindri's glob semantics needs the same change in both resolvers' `glob.zig`; #956 tracks their 64-segment fallback alongside #668.
- If Sindri ever reuses a module instance across calls, the exports must start freeing what they allocate.

## Links

- `libs/zig/sync-rust`, `libs/zig/sync-typescript`
- #912, #956
