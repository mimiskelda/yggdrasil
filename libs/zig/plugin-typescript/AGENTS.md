# plugin-typescript guidelines

- `sindri sync` builds `:wasm` with `build`'s remote cache configuration, so CI gets the module from Draupnir unless this package, `libs/zig/kdl`, the rules it goes through, the `zig` pin or the Zig cache seed changed ([decision 0110](../../../docs/decisions/0110-sync-resolvers-through-the-remote-cache.md)). The genrule unpacks the seed (`//libs/zig/curl:zig-cache`) before `zig build`; without it a cold build takes minutes instead of seconds.
