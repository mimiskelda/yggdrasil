# plugin-go guidelines

- No code comments, doc comments included (root `AGENTS.md`); the comment ratchet fails on any.
- While Sindri itself is changing, test with Zig directly: `zig build test` here, and `zig build -Doptimize=ReleaseSmall` (what `:wasm` runs) to check the Wasm build.
- The store layout must stay exactly what Go's modfetch reads (`cache/download/<esc mod>/@v/<esc ver>.{mod,info,ziphash}`, `<esc mod>@<esc ver>/`); see the [README](README.md#store-layout). Check a layout change against a real `go build` with `GOMODCACHE` set to a built store and `GOPROXY=off`.
- Take test vectors for `h1:` hashes from the Go toolchain (`golang.org/x/mod/sumdb/dirhash`), not from this package's own output.
- The affected decision must never select too few targets: when something is unknown, keep the candidate. Its head-only soundness argument is in the [decision record](../../../docs/decisions/2026-12-09-go-affected-from-the-module-store.md); a change to when a module counts as unchanged (`stableInner` in `src/affected.zig`) must keep that argument true, so update both together.
