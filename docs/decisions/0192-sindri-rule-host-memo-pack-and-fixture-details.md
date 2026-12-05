# 0192. Sindri rule host: memo pack format, unmemoized errors, validate-then-materialize and test guests

- Status: Accepted
- Date: 2026-12-04

## Context

Decision 0160 removes code comments. Several comments in `apps/sindri/src/roc_host/` recorded choices that the code cannot show and that no decision record or README held. `apps/sindri/README.md` ("Rule evaluation caches", "Rule protocol", "Sync"), `libs/roc/build-rules/README.md` and decisions 0112, 0141, 0142 and 0143 already hold the rest: the rules context digest and compile key, compiled rules in the remote cache, the compiled-module cache and its integrity checks, canonical ids in the evaluation memo key, the in-place per-key index write, concurrent rule compiles, the guest's imports and exports, and depset references as indices into `Output.depsets`.

## Decision

- **The memo pack is a batch, not the source of truth.** The per-key index files under `<store>/cache/eval/` and the output blobs in `LocalCas` stay authoritative. `<store>/cache/eval/pack` only batches them, so a memo hit costs a hash-map lookup instead of an index-file read plus a blob read. Skipping the pack write only makes a later run slower.
- **Pack format.** The magic `sindri-eval-pack-v1\n`, then records `key[32] | sha256(output)[32] | len: u64 LE | output`. A file with a bad magic or framing is ignored as a whole. An entry whose output does not match its hash is ignored when looked up, and the caller falls back to the index files.
- **Pack rewrite.** A run rewrites the pack (temp file and rename, so concurrent runs never see a partial file; the last writer wins) only if it used an entry the pack did not have. The new pack holds every entry the run used, always, then the old pack's other entries while it stays under `max_bytes` (128 MiB), so stale entries age out. The pack is read into one buffer of exactly its size, because it can be tens of MiB and a growing read buffer would copy it repeatedly.
- **Rule errors are never memoized.** An `{"error": ...}` result, a trap and an output that violates the protocol propagate before anything is stored, so a failing rule is evaluated again on the next run.
- **Validate, then materialize.** Materializing a guest's output first checks every local depset index, artifact id and transitive depset id; only then does it create the declared depsets. Nothing is created when validation fails. Generated paths are registered idempotently, so re-materializing a memoized output reuses the same artifacts.
- **`roc build` flags.** Sindri passes `roc build` its flags as `--flag=value` (`--target=wasm32`, `--output=<tmp>.wasm`), because roc 0.1 accepts only that form.
- **Hand-written test guests.** `wat_fixture.zig` builds rule guests from WebAssembly text, so tests exercise the real Wasmtime path without a `roc` compiler. `templateGuestWasm(template)` returns `template` with these ops expanded against the input JSON: `\x01<needle>\x02` is the raw JSON value after the first occurrence of `<needle>` (`null` if absent); `\x04<needle>\x02` is the same with a string's quotes removed (nothing if absent); `\x03` is the comma-separated ids of every `{"type":"depset","value":N}` in the input. A template without ops is a constant guest. Like the Roc rules, every guest imports `sindri.rule_error`, and it also imports an unused `wasi_snapshot_preview1.random_get`, which the host must link as a trap for the guest to instantiate. `ruleErrorGuestWasm(message)` reports `message` through `sindri.rule_error` and traps, like a Roc `crash`. The test `RuleCompiler` treats a stub `.roc` file as a template, after an optional first line holding the rule's provider declaration; a stub starting with `crash ` becomes an error guest with the rest of its first line as the message.

## Alternatives rejected

- Making the pack the source of truth: rationale not recorded.
- Compiling Roc rules in tests: needs a `roc` compiler; the hand-written guests do not.

## Consequences

- A corrupt or missing pack costs only speed; the per-key index answers.
- A change to the pack format must change its magic (decision 0112, point 5).
- A rule that fails is never served from the memo, so fixing what it observes is enough to make it pass.

## Links

- #903, #882; decisions [0112](0112-sindri-shared-local-store.md), [0141](0141-sindri-compiled-rules-in-the-remote-cache.md), [0143](0143-sindri-concurrent-rule-compiles.md), [0160](0160-no-code-comments.md).
- `apps/sindri/src/roc_host/eval_pack.zig`, `rule_cache.zig`, `wasm_host.zig`, `wat_fixture.zig`.
