# Sindri's Wasm host: no pre-linked modules, streamed memo keys or streaming output decoder

- Status: Accepted
- Date: 2026-12-07

## Context

hoddmimir issue 681 (audit item 2.16) proposed three changes to the Wasm host that runs Roc build rules and plugins (`apps/sindri/src/roc_host/wasm_host.zig`, `rule_cache.zig`): pre-link each compiled module once with `wasmtime_linker_instantiate_pre` instead of building a linker for every call; hash the canonical `RuleInput` through a hashing writer before the eval pack lookup, so a memo hit allocates neither `input_json` nor `key_hex`; and decode the guest's output with `std.json.Scanner` instead of a `std.json.Value` tree. The first would cover rules and plugins alike, since `callEntry` serves rule evaluation, plugin capability queries, sync resolvers and plugin stores. The issue asks for each to be measured and for a change to land only with a measurable gain.

Each was measured before anything was kept: ReleaseFast builds with frame pointers on an Apple Silicon Mac, on the benchmark fixture (`apps/sindri/bench`, 3,000 targets, seed 1, two Roc rules), with temporary timers around each step of `RuleEngine.evaluateRule` and `WasmHost.callEntry`. The baseline: on a warm `build //...` (`warm-noop-build`, 458 ms wall) the 3,000 memo hits take 23 ms of `rule_eval`; with the eval cache dropped, the 3,000 evaluations take about 360 ms of `rule_eval`, of which 29 ms is creating the store, linking and instantiating, and 89 ms the guest calls.

## Decision

Drop all three; nothing in the host changes.

- **Pre-linked modules.** Implemented (an `InstancePre` per module, cached in `WasmHost` and freed with the module, the `rule_error` callback reading its per-call state from the store's data) and measured. Store creation, linking and instantiation fell from 29.0 to 24.2 ms over 3,000 evaluations, 1.6 µs each: linking is the small part, while creating the store and the instance and copying the guest's memory stay. In 12 alternating cold-evaluation runs per binary the `rule_eval` phase had a median of 363 ms before and 380 ms after, with runs spread over 338 to 434 ms, so the 5 ms cannot be seen there (0.2% of `rule-change-analysis` at 2.4 s). Plugins call a module a few times per `sync`, so they gain less. Not worth a second cache keyed by module pointer that has to be kept in step with every module deletion.
- **Streamed memo keys.** `key_hex` is already a stack array (`std.fmt.bytesToHex` returns `[64]u8`), so the only heap allocation is `input_json`. Streaming the JSON into `std.Io.Writer.Hashing(Sha256)` produces the same key and cut serializing and hashing from 10.9 to 10.2 ms over 3,000 hits (0.23 µs each, 0.15% of `warm-noop-build`). The time is `std.json.Stringify` itself (4.7 MB of input JSON), not the buffer, and a miss would then serialize the input twice.
- **Streaming output decoder.** Building the `std.json.Value` tree takes 6.0 ms over 3,000 hits. Only tokenizing the same outputs with `std.json.Scanner`, the floor of any streaming decoder, takes 2.3 ms, so a decoder could save at most 3.7 ms per 3,000 hits (0.8% of `warm-noop-build`, whose runs spread by ±10 ms). It would mean a second, token-driven copy of `ir.parseRuleOutputValue` and of the depset parsing in `materializeGuestOutput`, with every validation and diagnostic kept identical. Parsing the tree with `.allocate = .alloc_if_needed`, which skips copying strings, measured the same 6.0 ms.

## Alternatives rejected

- Landing pre-linking alone, as the cheapest of the three: its gain is below the noise of the phase it targets, and the issue rules out complexity without a measurable gain.

## Consequences

- No behaviour, memo key or cache change. If evaluation becomes hot (for example many more targets, or parallel evaluation that makes per-call costs matter), the measurements above say where to look: the guest calls (about 30 µs each) and `std.json.Stringify` of the input dominate, not linking or the output tree.

## Links

- hoddmimir issue 681
- `apps/sindri/README.md`, "Profiling" and "Benchmark gate"
