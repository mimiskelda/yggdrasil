# Sindri's plugins share the sindri-plugin library

- Status: Accepted
- Date: 2026-12-09

## Context

The four Zig plugins (`libs/zig/plugin-{go,rust,terraform,typescript}`) each carried their own copy of the Wasm entry points, the `sindri_plugin` handshake, the JSON reply helper, the store's one-lock-file check and Go's `h1:` hash, and plugin-rust and plugin-typescript each carried a glob matcher. The copies had drifted: none declared a panic handler, so a panic reached Sindri as a bare Wasm trap; plugin-typescript's handshake errors left out `"protocol"`; and the plugins' glob matcher kept a 64-segment limit (a deeper path matched only itself) that Sindri's own matcher had dropped. An automated review of Sindri found this (HM-236 in the tracker).

## Decision

A library, `libs/zig/sindri-plugin`, holds what every plugin shares: `wasm.exportPlugin` (the `sindri_alloc` and `sindri_<capability>` exports and their ABI), `wasm.panic` (a `FullPanic` handler that reports through `sindri.rule_error`), `reply.handshake` and `reply.json`, `glob.match` (Sindri's matcher, without a segment limit) and `store.onlyLockfile`, `store.Entry` and `store.hash1`. Each plugin imports it by path, like `libs/zig/kdl`, and its `src/wasm.zig` only names its handlers. No protocol or capability version changes; plugin-typescript's handshake errors now carry `"protocol": 1`, like the other three.

## Alternatives rejected

- Fix the panic handler and the glob matcher in each copy: it keeps four copies that drift on the next change.
- Also replace the plugins' `genrule "wasm"` with a `zig_wasm_plugin` build rule, share the `writePackages` sync codec, and move apps/sindri's test fixture plugins onto the library in the same change: each is a separate change with its own tests (a new rule needs parity goldens), so each is a follow-up issue.

## Consequences

- A change to the plugin ABI, the handshake or the shared helpers is made once, in `libs/zig/sindri-plugin`.
- A test in apps/sindri (`src/engine/plugin_sdk_e2e_test.zig`) builds a panicking plugin on the library and checks that Sindri reports the panic's message.

## Links

- [`libs/zig/sindri-plugin/README.md`](../../libs/zig/sindri-plugin/README.md)
