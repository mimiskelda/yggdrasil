# sindri-plugin

The Zig library Sindri's plugins are written with: [plugin-go](../plugin-go/README.md), [plugin-rust](../plugin-rust/README.md), [plugin-terraform](../plugin-terraform/README.md) and [plugin-typescript](../plugin-typescript/README.md). It holds what every plugin needs and does not decide itself: the Wasm entry points, the `sindri_plugin` handshake, JSON replies, the glob matcher and the store helpers. The plugin protocols are in [Sindri's README](../../../apps/sindri/README.md#plugins).

## A plugin's `src/wasm.zig`

```zig
const sdk = @import("sindri_plugin");
const p = @import("plugin_go");

pub const panic = sdk.wasm.panic;

comptime {
    sdk.wasm.exportPlugin("go plugin", .{ .plugin = p.plugin, .store = p.store.respond });
}
```

- `exportPlugin(name, handlers)` exports `sindri_alloc` and one `sindri_<field>` per handler with the ABI Sindri calls: a UTF-8 JSON request at `(ptr, len)` in, `(out_ptr << 32) | out_len` out. A handler is `fn (Allocator, []const u8) Allocator.Error![]const u8`; running out of memory calls `sindri.rule_error` with `<name>: out of memory` and traps.
- `panic` reports a panic's message through `sindri.rule_error` before trapping, so Sindri names it instead of a bare Wasm trap. The root file of the Wasm module must declare it.

## Modules

- `wasm`: `exportPlugin`, `panic`, `crash` (report a message and trap) and `pack`.
- `reply`: `json` and `jsonOptions` (a value as a JSON reply), `handshake` (the answer to `{"protocol": 1, "request": "plugin"}`, given the plugin's capabilities) and `protocol_version`.
- `sync`: the [sync protocol 3](../../../apps/sindri/README.md#writing-a-sync-plugin) types. `protocol_version` (the number a plugin gives for `sync` in its handshake), `Rule`, `Kind` (`required`, `default`, `existing`), `any_rule` (`"*"`), `Option` and `Declaration` describe what a plugin can emit (with `paths`, the globs of files whose paths but not contents it reads); `declare` writes the answer to the `declare` request from a `Declaration`, `packages` the answer to a `resolve` request from the plugin's `Target`s (sorted so each directory's targets are consecutive; `Dep` is an `import` key or a `dir`/`name` target, `files` is written only when set, `attrs` only when not empty), and `failure` an error reply in the same `{"protocol":3,"error":…}` envelope. `respond(a, input, File, declaration, resolve)` is a plugin's whole `sindri_resolve` handler: it parses the request (its `files` as the plugin's `File` type, `paths`, `skip`), refuses malformed JSON (`malformed sync request`), another protocol (`unsupported sync protocol <n>`) and an unknown request (`unknown request`), answers `declare` from the `Declaration`, and on `resolve` calls `resolve(a, Input(File), &message)` and writes its `Target`s with `packages`, or its `error.InvalidInput` message with `failure`. `Skip` parses one entry of a resolve request's `skip` list (`skip: []const sdk.sync.Skip = &.{}` in the plugin's request struct), and `Skips.has(rule, dir)` says whether a rule is skipped in a package directory, with `glob.match`. A plugin keeps its rules in one table that both its resolver and its `Declaration` read, so what it emits and what it declares cannot drift.
- `glob`: `match`, the `**`/`*`/`?` path matcher Sindri's loader uses, with no limit on the number of segments.
- `store`: `onlyLockfile` (the one lock file a store takes, or the error that names them all; a store request names no store, so the error names the lock files only), `Entry` (a store listing's file) and `hash1` (Go's `h1:` directory hash over a listing).

## Building

A plugin imports the library by path (`../sindri-plugin/src/root.zig`) and its BUILD.kdl `lib` depends on `//libs/zig/sindri-plugin:lib`. Test it with `./sindri run //libs/zig/sindri-plugin:test`.
