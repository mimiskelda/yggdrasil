# The Zig build rules move to Zig

- Status: Accepted
- Date: 2026-12-08

## Context

[2026-12-08-sindri-rules-in-zig](2026-12-08-sindri-rules-in-zig.md) moves Sindri's build rules from Roc to Zig one family at a time. This record covers the Zig family (hoddmimir issue 1117): `zig_binary`, `zig_cache`, `zig_cc_runtime`, `zig_compile`, `zig_fmt`, `zig_fmt_check`, `zig_install`, `zig_library` and `zig_test`, and their helper module `platform/Zig.roc`. Two of them build Sindri itself, so two hash inputs name their files: the `./sindri` launcher's source hash (`zig_compile.roc` and `platform/Rust.roc`) and the sync resolver cache key (`zig_library.roc`).

## Decision

- Each rule is now `libs/roc/build-rules/<rule>.zig`, byte-identical to its Roc rule over the parity fixtures in `testdata/parity/<rule>/` (errors included), and the Roc file is deleted. `platform/Zig.roc` is ported to the rule library as `libs/zig/sindri-rule/src/zig.zig` (`sr.zig`), with the `test_action_lines`, `cache_action_lines` and `test_run_lines` scripts `zig.test.mjs` runs.
- The launcher hashes `zig_compile.zig` and the library's `src/rust.zig` (whose `zigLinks` gives the Rust link arguments) in place of `zig_compile.roc` and `platform/Rust.roc`, and its hash format goes to version 4. The sync resolver cache key names `zig_library.zig`.
- `platform/Zig.roc` stays until the Roc platform is deleted (hoddmimir issue 1119): no rule here imports it any more, but a workspace's Roc overlay rule may `import pf.Zig`, and removing it would break that overlay.

## Alternatives rejected

- Deleting `platform/Zig.roc` with the rules: it changes the platform an overlay compiles against, which belongs with the platform's removal, not with a byte-identical port.
- Hashing the whole rule library into the launcher hash: the Roc launcher hashed only `zig_compile` and the module giving its link arguments; widening the inputs is a separate change.

## Consequences

- The launcher hash changes once, so launchers build Sindri from source until the next release records a prebuilt binary for the new hash.
- `platform/Zig.roc` and `sr.zig` are two copies of the same helpers until hoddmimir issue 1119.

## Links

- hoddmimir issue 1117 (this port), hoddmimir issue 1049 (the move), hoddmimir issue 1119 (the platform's removal).
- `libs/zig/sindri-rule/src/zig.zig`, `libs/roc/build-rules/zig_*.zig`, the repo-root `sindri` launcher, `.github/actions/sync-cache/sync-cache.mjs`.
