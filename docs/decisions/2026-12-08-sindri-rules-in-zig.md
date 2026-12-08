# Sindri build rules move from Roc to Zig

- Status: Accepted
- Date: 2026-12-08

## Context

Sindri's build rules are Roc apps on the platform in `libs/roc/build-rules/platform`, compiled to Wasm by `roc build` and run in Wasmtime ([0109](0109-sindri-rule-declared-providers.md), [0141](0141-sindri-compiled-rules-in-the-remote-cache.md) to [0143](0143-sindri-concurrent-rule-compiles.md), [0148](0148-sindri-rules-from-a-pinned-archive.md)). The owner decided that rules become Zig compiled to Wasm and that Roc goes away once every family is ported (hoddmimir issue 1110, under hoddmimir issue 1049). His reasons:

- A rule's purity comes from Wasm, not from Roc: the module imports only `sindri.rule_error`. A Zig rule compiled to the same ABI is exactly as pure.
- The boundary is JSON bytes, so Roc's types stop at `Rule.run`: the platform carries a hand-written `JsonValue`, and Sindri validates the output again on its side.
- Roc costs a pre-release compiler, a host shim tied to Roc's `List` layout and reference counts ([0202](0202-build-rules-platform-core-details.md)) and workarounds ([0208](0208-rule-encoder-avoids-list-concat.md)).
- The engine, the plugins (`libs/zig/plugin-*`) and the rules become one language, with one Zig definition of the rule protocol.
- Verbosity does not matter: agents write the rules.

Families move one at a time, in parallel, so Roc and Zig rules must coexist.

## Decision

**Authoring.** A rule is `<rules_dir>/<rule>.zig`: a top-level `pub const declared_providers = .{ "DefaultInfo", ... };` and `pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output`, written against the library `libs/zig/sindri-rule` (module `sindri_rule`). The library holds the protocol types, the `std.json` decoder and an encoder that writes the fields in the order and escaping of the Roc platform, the entry point (arena allocator, panic and `ctx.fail` turned into `rule_error` or an `{"error": ...}` result), the providers check, and the generic helpers ported from the Roc platform: `attr`, `target`, `cmd`, `action`, `exec`, `toolchain`. A rule imports `std` and `sindri_rule` (and, in an overlay, uppercase helper modules), never another rule. Family helpers (Bun, Rust, Terraform, ...) become `src/<family>.zig` in the library.

**Loading model (a): Sindri compiles the rule.** For a `.zig` rule Sindri runs the Zig it finds (`SINDRI_ZIG`, else `zig` on `PATH`, the mise pin) with `build-exe -target wasm32-freestanding -O ReleaseSmall -fno-entry -fstrip --export=sindri_alloc --export=sindri_eval`, the library's `entry.zig` as root module, the rule as module `rule` and the library as `sindri_rule`, and caches the Wasm exactly as it does a Roc rule's. The compile key's context is per language: Roc rules keep today's (every `.roc` file, the host object, `roc version`), so no Roc rule recompiles; Zig rules use every top-level `.zig` file, `sindri-rule/src/*.zig` and `zig version`, which is only queried when the tree has a Zig rule. The Wasm ABI and the JSON protocol are unchanged.

**Side by side.** A rule is whichever of `<rule>.roc` and `<rule>.zig` exists; both in one directory is an error naming both files. The same holds in an overlay, where an uppercase `.zig` is a helper module, and an overlay `.zig` can override a base `.roc` and the reverse. The rules tree reaches the library as `sindri-rule/` (in this repository a symlink to `libs/zig/sindri-rule`; the archive ships `sindri-rule/src/*.zig`, [0219](0219-publishing-the-rules-archive.md)); a composed overlay tree links it like `platform/`.

**Read without evaluating.** Sindri reads `declared_providers` from the `.zig` source text (the `.{ ... }` tuple of string literals in a declaration starting a line), as for Roc, so selection by provider compiles nothing; the library enforces the same list at comptime and runtime. The protocol version is the line `pub const protocol_version = N;` in `sindri-rule/src/protocol.zig`, read as text like `platform/Rule.roc`'s.

**Protocol 4.** A rules tree with Zig rules needs a Sindri that loads them: an older Sindri would find no `genrule.roc` and fail with "no rule". Both declarations become 4 and Sindri speaks 2 to 4, so an older Sindri refuses the new rules naming both versions, and `sindri pin rules` warns before the pin. The wire format did not change.

**Byte-identical port.** A ported rule's output must equal the Roc rule's byte for byte. `libs/roc/build-rules/rule-parity.ts <rule>...` compiles the Roc rule (from the tree, or from `--ref`, default `origin/main`, once the `.roc` is deleted) and the Zig rule, runs both modules over `testdata/parity/<rule>/*.json`, and compares the outputs, errors included. The fixtures are the Roc `expect` cases, edge cases (escapes, the root package, every error path) and inputs captured from this repository's own targets: 68 for the five rules here, all byte-identical. `--golden` records the Roc output beside each fixture, and `//libs/roc/build-rules/zig-tests:test` checks the Zig rule against it on every run, so the proof outlives `roc`. The fixtures are excluded from `bun fmt`, which would rewrite number literals such as `1E0`.

Measured 2026-12-08 on darwin arm64 (`rule-parity.ts --measure`; lines are non-blank source lines before the tests; cold compile is an empty Roc cache and empty Zig caches; evaluation is the median over the fixtures, in Bun's Wasm engine):

| rule | lines Roc / Zig | cold compile Roc / Zig | Wasm Roc / Zig | evaluation Roc / Zig |
|---|---|---|---|---|
| genrule | 83 / 45 | 1.41 s / 1.75 s | 131 KB / 55 KB | 36 µs / 23 µs |
| concat_files | 53 / 29 | 1.41 s / 1.58 s | 157 KB / 54 KB | 58 µs / 29 µs |
| run_binary | 16 / 9 | 1.01 s / 1.51 s | 112 KB / 51 KB | 28 µs / 29 µs |
| run_test | 16 / 9 | 1.09 s / 1.54 s | 118 KB / 51 KB | 25 µs / 26 µs |
| smoke_test | 117 / 113 | 2.28 s / 1.76 s | 241 KB / 82 KB | 39 µs / 32 µs |

With Zig's global cache warm (the usual case after the first rule) a Zig rule compiles in about 0.9 s. The Sindri benchmark result is in the pull request.

## Alternatives rejected

- **(b) Rules built to `.wasm` by ordinary Sindri targets, the engine only loading prebuilt Wasm** (the owner's preferred end state; the archive would ship Wasm and a consuming workspace would need no rule compiler). In this repository it has a bootstrapping problem: the rules are what build targets, so the target that compiles `genrule.zig` would itself need `genrule` (or another rule) already compiled, and overlays would need a build step before Sindri can load the workspace. Plugins avoid this only because a plugin build runs on rules that already exist ([2026-12-07-plugin-stores-from-workspace-labels](2026-12-07-plugin-stores-from-workspace-labels.md)). Filed as a follow-up under hoddmimir issue 1049: the archive can ship prebuilt Wasm with (a) kept for `rules_dir` and overlays.
- **The library embedded in Sindri:** it would tie rule library changes to Sindri releases and put rule code in the engine.
- **Keeping the protocol at 3:** an older Sindri would load such a tree and fail per rule with "no rule 'genrule'", not with the version message.
- **One compile context for both languages:** every Zig edit during the migration would recompile every Roc rule.

## Consequences

- Workspaces with Zig rules need Zig on `PATH` (or `SINDRI_ZIG`) like they need `roc`; a workspace without Zig rules does not.
- The remaining families (buf; bun and ts; npm, release and github_release_asset; rust and cargo; zig; terraform; roc) port in parallel on this pattern, each adding at most its own `src/<family>.zig` to the library. The last step deletes the Roc platform, host shim, Roc pin, Roc-only engine code and caches, renames the directories and settles the archive format.

## Links

- hoddmimir issues 1110 and 1049.
- `libs/zig/sindri-rule/README.md`, `libs/roc/build-rules/README.md` ("Writing a rule in Zig"), `apps/sindri/README.md` ("Rule protocol").
