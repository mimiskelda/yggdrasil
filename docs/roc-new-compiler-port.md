# Porting the build rules to the new Roc compiler (0.1.0-RC2)

Spike, 2026-11-28. This asks what it would take to move `libs/roc/build-rules` and Sindri's Roc host from the old Rust compiler to the new Zig compiler.

- The old compiler is `alpha4-rolling`, built from `d73ea109cc2`. Upstream deleted its code (roc-lang/roc#9560).
- The new compiler is `0.1.0-RC2`, built from `ee835686f9` and published 2026-11-25.

## Outcome

The port was done on RC2 right after this spike, rather than waiting for 0.1.0 final as recommended below, and every platform module and rule in `libs/roc/build-rules` uses the new language. Moving to 0.1.0 final was a pin bump alone: 0.1.0 (2026-11-30) adds three commits to RC2, all for record defaults through aliases, and the rules needed no changes. The sections below are the assessment as written before the port; "the prototype" refers to the spike code that became the first ported modules. The `StrEq` workaround that landed on main meanwhile (#32) was dropped in the port, with its regression tests kept as plain `==` tests. Sindri now compiles each rule module once per run and caches it (the module cache recommended below), which removes the evaluation cost of the larger Wasm: on the 500-target genrule benchmark, cold evaluation takes about 0.2 s and a run with every cache wiped about 1.3 s, for both compilers.

## Recommendation: go, as one big-bang PR after 0.1.0 final, not on RC2

The port is feasible and fairly cheap.

- **No blockers, no compiler bugs.** The spike found no blocker and hit no compiler bug.
- **Small host change.** The Sindri host contract (`sindri_alloc`/`sindri_eval`/`sindri.rule_error`) carries over unchanged, so Wasmtime needs no changes. Sindri itself needs only a one-line argv change.
- **The miscompile is fixed.** The small-string `==` miscompile that `StrEq.roc` works around is fixed in RC2.
- **Identical output.** Rule output is byte-for-byte identical to alpha4 on every input we tried.

The cost is mostly a mechanical language port of about 3,000 lines of Roc, and one real regression: Wasm output is about 1.7x larger, so cold rule evaluation in Sindri is about 45% slower. Fixing Sindri's per-target Wasm recompile, hot spot 1 in the tofu benchmark, fully absorbs that regression.

- **When:** pin `0.1.0` once it ships. RC1 and RC2 differ by only 3 commits, and the 0.1.0 milestone has 0 open issues, so expect that within weeks. Do not pin an RC.
- **Effort:** about 2–3 engineer-days end to end. Most of that is the rules port, which is mostly mechanical.

## What was proven end to end

1. **The new platform shape builds and runs under Sindri.**
   - RC2 was installed in a scratchpad. `mise exec github:roc-lang/roc@0.1.0-RC2` also works with no extra config.
   - A new-style platform and a new `host.zig` build with `roc build --target=wasm32`.
   - The real `sindri` binary ran the result with an unchanged `wasm_host.zig`. Normal output, `crash` → `sindri.rule_error` → `RuleFailed`, and large reallocating outputs (160 KB string) all work.
2. **Ported modules and rules pass their tests and build.**
   - Ported: `Json` (as `JsonValue`), `Rule`, `Attr`, `Target`, `Bun`, `genrule` and `bun_test`, with all of their `expect`s.
   - `roc check`, `roc test` and `roc fmt --check` pass. Test counts: JsonValue 17, Rule 23, Attr 54 (one expect added), Target 36, Bun 41, genrule 80, bun_test 76. RC2 counts imported modules' expects too.
   - Both rules build to wasm32.
3. **Output is identical.** 20 genrule and 8 bun_test inputs produced identical output JSON from the old and new Wasm, under `--opt=speed`, `size` and `dev`.
   - The inputs cover the error paths, u64-max ids, `\u` escapes and surrogates, control characters, long strings and `env` overrides.
4. **genrule runs in a real Sindri workspace.** The ported genrule drove a 500-target workspace with dependency chains through `sindri build`. This used a `SINDRI_ROC` wrapper for the flag syntax, described below.
5. **Small-string `==` is correct.**
   - A probe rule (`small_str_eq.roc` in the spike prototype, in commit `4eb0af0`) compares JSON-decoded keys with literals of 0–44 bytes. The range covers the wasm32 small-string cutoff (11 bytes) and the 64-bit one (23 bytes).
   - All 238 comparisons agree with a byte-wise comparison under speed, size and dev.
   - The genrule `out`/`outs` lookup that motivated `StrEq.roc` also behaves correctly.

Not exercised:
- Linux and Windows.
- Toolchain, Exec and the other 19 rules.
- The tofu rules, which live on the unmerged `tofu-stack-scale-benchmark/perf` branch, so the full tofu benchmark was not run. A 500-target genrule benchmark stands in for it below.

## Platform and host ABI: what changes

| Area | alpha4 (today) | RC2 |
| --- | --- | --- |
| Platform header | `requires {} { rule : Input -> Result Output Str }`, `provides [rule_for_host]` | `requires { rule : Rule.Input -> Try(Rule.Output, Str) }`, `provides { "sindri_rule": rule_for_host }`, plus a `targets: { inputs_dir: "targets/", wasm32: { inputs: ["host.wasm", app], output: Shared, exports: ["sindri_alloc", "sindri_eval"] } }` section |
| Entry symbol | `roc__rule_for_host_1_exposed_generic(out *RocList, in *RocList)` | `sindri_rule(RocList) -> RocList`: natural C ABI, the string you choose in `provides`. Zig `callconv(.c)` handles sret/indirect passing. |
| Host build | `roc` compiles `platform/host.zig` itself, calling `zig` from PATH | `roc` links a **prebuilt relocatable object** `platform/targets/wasm32/host.wasm` with its embedded LLD. Something must run `zig build-obj host.zig -target wasm32-freestanding -O ReleaseSmall -fstrip -fPIC -ffunction-sections -fdata-sections`. `roc` no longer needs `zig` on PATH. |
| Runtime symbols | `roc_alloc(size, align)`, `roc_realloc(ptr, new, old, align)`, `roc_dealloc(ptr, align)`, `roc_panic(*RocStr, tag)`, `roc_dbg(*RocStr x3)`, `roc_memset` | `roc_alloc(len, align)` (must not return null), `roc_realloc(ptr, new_len, align)` (**no old size**), `roc_dealloc(ptr, align)`, `roc_dbg(ptr, len)`, `roc_expect_failed(ptr, len)`, `roc_crashed(ptr, len)`. No `RocOps` argument. |
| Layouts | `RocStr`/`RocList` = `{bytes, len, cap}`; capacity stored plain | `RocList` = `{bytes, length, capacity_or_alloc_ptr}`, but `RocStr` = `{bytes, capacity_or_alloc_ptr, length}`. Capacity is stored `<< 1` (low bit marks a seamless slice). Refcount word before data; 0 = static. |
| Exports and memory | everything exported; 16 MiB initial memory | `--gc-sections --strip-all`: only the listed `exports` plus `memory` and stack globals; 8 MiB initial memory (`--wasm-memory`, `--wasm-stack-size` tune it) |
| CLI | `roc build --target wasm32 --output X`, `roc format`, `roc check`, `roc test` | `--flag=value` **only** (`--target wasm32` fails with "missing flag value"), `roc fmt`, `roc check`, `roc test` (native only; rejects `--target`) |

The prototype `host.zig` is about the same size as today's (118 lines vs 110). The only non-obvious part: the 16-byte size header that alpha4's host already used now also serves `roc_realloc`, because `roc_realloc` no longer passes the old size. `sindri_alloc` keeps its trick of writing a zero refcount word before the input buffer, so Roc treats the input as static and never frees it.

## Language changes the rules need

The ported files kept their line counts (JsonValue 400→435, Rule 417→418, Attr 153→161, Target 187→185, Bun 82→80, genrule 130→135, bun_test 73→78). Every edit fell into one of these patterns.

**Module structure**

- `module [..]` headers are gone. `Rule.roc` must define a type named `Rule`, so the namespace modules become `Rule :: [].{ Input : {..}, run : .., ... }`.
- Rules still write `import pf.Rule exposing [Input, Output]`.
- The platform must `import` every module it `exposes`.
- **`Json` is a reserved builtin name**, so `platform/Json.roc` becomes `JsonValue.roc`, and its type is `JsonValue := [Null, Bool(Bool), ...]`.
- Nominal (`:=`) types need an explicit `is_eq : _` before `==` works on them.

**`package` is a keyword**

`package` can't be a record field, so `Input.package` must be renamed (to `pkg` in the prototype). The wire JSON key stays `"package"`. That touches `Rule.roc` and the 8 files that use `.package` today.

**Syntax**

- `List U8` → `List(U8)`.
- `Result a e` → `Try(a, e)`.
- `[Some RunSpec, None]` → `[Some(RunSpec), None]`.
- `when x is A -> e` → `match x { A => e }`. Guards still work.
- Multi-statement bodies need `{ }`, including `expect { }`.
- `if c then a else b` → `if c a else b`.
- `Bool.true` → `Bool.True`.
- `{ base & f: x }` → `{ ..base, f: x }`.
- `"""` strings → `\\`-prefixed lines. The escapes are unchanged, so the contents carry over verbatim.

**No point-free helpers**

- `.key` accessor functions are gone: write `|a| a.key`.
- Tags can't be passed as functions: write `|s| String(s)`.

**Builtins**

| alpha4 | RC2 |
| --- | --- |
| `List.walk` | `fold` (same for `walk_with_index`, `walk_try`) |
| `List.len(xs)` | `xs.len()` (static dispatch) |
| `List.set` | returns a `Try` |
| `Result.with_default(x, d)` | `x.ok_or(d)` |
| `Result.is_err(x)` | `x.is_err()` |
| `Result.try` | no method; use `match` |
| `Num.to_str(n)` | `n.to_str()` |
| `Str.to_u64` | `U64.from_str` |
| `0u32` | `0.U32` |
| `Num.to_u8` | `.to_u8_wrap()` |
| `Num.shift_left_by` | `.shl_wrap` |
| `Num.bitwise_and(a, b)` | `a.bitwise_and(b)` |

**Formatter**

- Indents with tabs.
- Sorts `exposing` lists.
- Rewrites `requires {} {..}` to `requires {..}`.
- `release_asset.test.mjs` extracts the `script` literal from `release_asset.roc` with a regex that assumes 4-space indentation and `"..."` lines, so it needs updating with the port.

## Tooling comparison

All timings are on macOS arm64, from `/usr/bin/time -p`.

| | alpha4 | RC2 |
| --- | --- | --- |
| `roc check <rule>` | about 0.02–0.03 s | 0.03–0.07 s |
| `roc test <rule>` | 0.33–0.58 s (own expects only) | about 0.05 s with `--opt=dev` (default), includes imported modules' expects; `--opt=speed` 2.7 s |
| `roc fmt --check` (`format` in alpha4) | about 0.02 s | about 0.01 s. A parse error fails the whole run (`error.ParsingFailed`); a single file can't be skipped. |
| `roc build --target wasm32` per rule | 1.0–1.3 s | 1.0–1.1 s (`speed`), 0.8 s (`size`), 0.24 s (`dev`) |
| genrule.wasm | 65,308 B (code 62.8 KB, 14 exports) | 112,906 B with `speed`, the smallest option (code 108 KB, 6 exports). `size` gives 132 KB (sic), `dev` 322 KB, `--specialize=no` 231 KB. A trivial rule is 2.7 KB, so the growth is in the JSON and rule code, not in fixed overhead. |
| Compiler download / install | 100 MB installed | 92.6 MB tarball, 277 MB installed |

Sindri benchmark: 500 genrule targets in chains of 10, `sindri build //... -j 8`. "Cold-eval" wipes only `.sindri/cache/eval`, so actions hit the action cache and the time is rule evaluation. Each cold-eval figure is the median of 3 runs.

| | alpha4 | RC2 |
| --- | --- | --- |
| Everything cold | 7.35 s | 9.08 s |
| Rule compile + eval (rule cache wiped) | 6.45 s | 8.47 s |
| Cold eval only | 5.18 s (about 10.4 ms per target) | 7.42 s (about 14.8 ms per target) |
| Warm (all memo hits) | 0.16 s | 0.14 s |

In Bun's WebAssembly, the eval itself (instantiate plus call) is about the same for both compilers: 144 µs per call for RC2 `speed` against 152 µs for alpha4. The Sindri gap therefore comes from `wasmtime_module_new` recompiling a 1.7x larger code section for every target, the cost the tofu benchmark measured at 87% of main-thread samples during analysis. If Sindri caches the compiled module per rule digest, the size regression shrinks to a once-per-rule cost of a few milliseconds. Do that fix first, or with the port. It is worth more than the port on its own: most of the 11 ms per target on the tofu benchmark.

## Blockers and upstream bugs

**Blockers:** none found.

**Upstream bugs:** no compiler crash or miscompile on this code with `--opt=speed`, `size` or `dev`. The spike prototype's `repros/` (commit `4eb0af0`) held three one-file examples of language rules the port hit (reserved `Json`, the `package` keyword, nominal types needing `is_eq`). They look intentional, not bugs.

Open upstream wasm32 issues to watch (from the issue tracker, 2026-11-28):

| Issue | Problem | Relevance |
| --- | --- | --- |
| roc-lang/roc#13426 | `--opt=dev` wasm32 string-pattern miscompile | Use the default `--opt=speed` for rules |
| roc-lang/roc#13579 | `--opt=size` LLVM crash on some programs | Same as above |
| roc-lang/roc#13448 | Capacity-encoding and `host_alloc` overflow edges | Pathologically large inputs only |
| roc-lang/roc#13194 | `Dict` growth on wasm | The rules don't use `Dict` |
| roc-lang/roc#13459 | May add a 7th runtime symbol (hash seed) | That would be a host ABI addition |

Things to handle in the port, not bugs:

- RC2 accepts only `--flag=value`.
- `roc test` can't target wasm32, so a codegen bug specific to wasm32 is only caught by running the Wasm. That is no worse than today, but see the plan below.
- The host object must be built outside `roc`.

## Risk of RC churn

**Low for 0.1.0 itself:**
- RC1 (`0.1.0_RC1`, 2026-11-21) to RC2 (`0.1.0-RC2`, 2026-11-25) is 3 commits, all fixes to record defaults through aliases.
- The 0.1.0 milestone has 0 open issues; the RC2 milestone has 3.
- The 65 commits on `main` since RC2 are internal: codegen and linker, tests, caching. None renames builtins or changes syntax.
- Note the tag spellings differ: an underscore in RC1, a hyphen in RC2.

**Moderate after 0.1.0:**
- The tutorial still says to expect missing features and bugs.
- The 0.1.1 milestone has 56 open issues.
- The host ABI may grow: #13459 could add a hash-seed symbol.

**Mitigations:**
- Pin exact versions, never `latest` or an RC.
- Keep the shim small. It already is.
- Hash `roc version` into the rule cache key, which Sindri already does.
- Add a test that runs real rule Wasm through `WasmHost`, so a compiler bump that changes the ABI or codegen fails CI instead of builds.

## Migration plan

**Big-bang, in one PR.** An incremental, per-rule migration isn't practical:
- Every rule imports the same `pf` platform, and the two compilers can't share platform modules: different headers, module system and syntax.
- Sindri resolves a single `SINDRI_ROC` and `rules_dir`.

Running both would mean a second rules dir, a second compiler pin, and Sindri choosing a compiler per rule. That's more work than porting about 3,000 mechanical lines, and it would have to be torn down afterwards.

**Ordering, inside the PR or as small preparatory PRs:**

1. **Preparatory, on alpha4, mergeable now.**
   - Cache the compiled Wasmtime module per rule digest in `WasmHost` (tofu hot spot 1). This hides the size regression.
   - Add a Sindri test that compiles one real rule with `$SINDRI_ROC` and runs it through `WasmHost`.
2. **Sindri.**
   - `rule_cache.zig`: use `--target=wasm32`, `--output=<path>` (about 2 lines plus its doc comments).
   - Build `platform/targets/wasm32/host.wasm` from `host.zig` with the pinned `zig` before `roc build`, either in the launcher or in `RuleEngine`. The alternative is to commit the 2.7 KB object together with a `zig build-obj` drift check. Building it is cleaner, because the rules-context digest already covers `host.zig`.
   - `./sindri` launcher: `roc` no longer needs `zig` on PATH. Keep `zig` there for the host object build.
3. **Platform** (`platform/*.roc`, `host.zig`): port the 9 modules (about 1,600 lines, 5 already done in the prototype). Rename `Json` → `JsonValue` and `Input.package` → `Input.pkg`.
4. **Rules** (23 files, 1,378 lines): mechanical, about 5–10 minutes each for the small ones, 30 minutes each for `release_asset` and `smoke_test`.
   - `roc_format.roc`: `roc format` → `roc fmt`.
   - `roc_check.roc`: unchanged.
   - Drop `StrEq.roc` and its call sites if the `roc-string-equality-bug/fix` branch has merged by then. If it hasn't, don't merge it; the port makes it unnecessary.
5. **Tests and docs.**
   - Update `release_asset.test.mjs`'s source scraper for the new formatting.
   - Update the `libs/roc/build-rules/README.md` and `CONTRIBUTING.md` mentions of `roc format` and of `roc` calling `zig`.
6. **Pin and CI.**
   - Set `"github:roc-lang/roc" = "0.1.0"` in `mise.toml`.
   - CI keeps running `//libs/roc/build-rules:check` and `:fmt-check`.
   - Add a `roc test` target: the old CI never ran the 170 rule `expect`s, and RC2 runs them in about 50 ms per file.

**Interaction with the toolchains work.** The toolchains work will pin toolchains per OS/arch in `WORKSPACE.kdl`. RC2 fits it well:
- Stable per-platform tarball names and GitHub-published sha256 digests (below).
- No external `zig` needed by `roc`.

Do the toolchains work and the port in either order, but don't pin Roc twice. If toolchains lands first, pin alpha4 there and have the port switch the entry. If the port lands first, it changes `mise.toml` and toolchains moves Roc over with everything else. `host.wasm` is a target-independent wasm32 object, so it needs no per-OS variant. RC2 digests, for reference (pin the 0.1.0 equivalents):

| Asset | sha256 |
| --- | --- |
| `roc-macos_apple_silicon-0.1.0-RC2.tar.gz` | `50e044ad7d44a4c175ad6ac9c642ab9b82a2fbd3b9da207a33ec1f4c7939d1d2` (verified locally) |
| `roc-macos_x86_64-0.1.0-RC2.tar.gz` | `a4cd27500443958ae255d28315c82c04d091ab482aba78a9cbbfec6ee8f7bdca` |
| `roc-linux_x86_64-0.1.0-RC2.tar.gz` | `12a1b5f2c5b02ad87c8ad2afecf5af2c195baf5b004492bddd40bd5398f8f3bb` |
| `roc-linux_arm64-0.1.0-RC2.tar.gz` | `79ad3dcd6655c83e9f64dc875b934056f0815e1e46569fc44aed6c8026a531a8` |
| `roc-windows_x86_64-0.1.0-RC2.zip` | `ee65c2c87aafc1a1f1d7b9263ff5e123f17dbf2398b09b80c4d7d0ad116c7a61` |

## Effort estimate

| Work | Files | Estimate |
| --- | --- | --- |
| Wasmtime module cache (recommended first) | `apps/sindri/src/roc_host/wasm_host.zig`, `rule_cache.zig` | 0.5 day |
| Sindri flag and host-object build, launcher | `rule_cache.zig` (+ tests), `sindri` | 0.25 day |
| Platform port | `platform/*.roc` (9), `host.zig` (prototype covers about 75%) | 0.25 day |
| Rules port, including the `package` → `pkg` rename | 23 `*.roc` | 0.5–0.75 day |
| Test scraper, docs, pin, CI `roc test` target | `release_asset.test.mjs`, READMEs, `CONTRIBUTING.md`, `mise.toml`, `BUILD.kdl`, CI | 0.25 day |
| Verification on Linux in CI, review | | 0.5 day |

**Total: about 2–3 days.** The port proper (without the Wasmtime cache) is about 1.5–2 days. The tofu rules add about 600 lines (about 0.25 day) if they merge first.

## Go / no-go

**Go.** Port as one PR when Roc 0.1.0 final ships. Land the Wasmtime module cache first, so the 1.7x Wasm size costs nothing per target.

**No-go on RC2 itself.** It works, but pinning an RC trades an abandoned compiler for one that will be superseded in weeks. 0.1.0 is due soon and the RC delta is tiny, so waiting costs little. If 0.1.0 slips past roughly a month, porting on RC2 is an acceptable fallback, since RC1→RC2 shows little churn.
