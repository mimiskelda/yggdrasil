# 0109. Rules declare their providers statically; selection is "targets that provide X"

- Status: Accepted
- Date: 2026-12-02

## Context

Sindri had three overlapping ways to say what a target is ([#526](https://github.com/mimiskelda/hoddmimir/issues/526)): `--kind <rule>` (the rule's name; `publish-npm.mjs`, `native-build.mjs` and `native-plan.mjs` select with it), hand-written tags (`ci=always|affected`, `manual`, `all-packages`) and the `TestInfo` provider of [0101](0101-sindri-test-command.md), which `sindri test` found by evaluating every selected target's rule. The owner wants one mechanism and `--kind` gone, BUILD files purely declarative (no macros, ever), and Sindri as fast as it is: selection must stay parse-only (no rule evaluation to answer `query` or `--affected`), be covered by the benchmark gate, and not slow the existing scenarios. Provider values come from evaluating a rule (about 0.3 s memoized and 2 s plus 6 s of `roc build` cold at 20,000 targets), so a target's providers cannot be read per target at selection time.

## Decision

**Providers are the one mechanism; each rule declares them statically.** Owner's choices in #526 (options A to E, all as recommended):

- **The declaration.** Every rule file has a top-level literal, `declared_providers = ["DefaultInfo", "TestInfo"]`, the exact set of provider names every target of the rule carries. The platform requires it (`requires { rule, declared_providers }`), so a rule without one does not compile. An inventory of the 36 rules found no provider that depends on attributes, so "exact" costs no rule a split today.
- **Read without evaluating.** Sindri reads the literal from `<rules_dir>/<rule>.roc` as text (`loader/rule_decl.zig`: a line starting `declared_providers =`, then a list of string literals; anything else is an error naming the rule), once per distinct rule per process (`engine/rule_decls.zig`). There is no persistent cache: hashing a source to look it up costs the same read as parsing the literal, and there are about 40 rules. `query` and `--affected` stay parse-only.
- **Checked against the result.** The platform glue (`Rule.run`) fails a result whose provider names differ from the declaration, and Sindri checks every evaluated or memoized result against the text it read (`pipeline.zig`, `checkDeclaredProviders`), so selection can trust the declaration.
- **Selection.** `--provides <Name>` (repeatable, ORed) on `query`, `build`, `run` and `test`, and `provides(Name, x)` in the query language (0099), both A (c). Names are open: anything a rule provides is selectable. `sindri test` now picks its tests from the declarations (`TestInfo`) during selection and evaluates only their cone; a selection without a test fails before any rule is compiled ([0101](0101-sindri-test-command.md)'s "selection after analysis" is replaced).
- **Built-in behaviours (planned).** Sindri owns a small closed set of provider names it acts on; every other name is only selectable. A rule carries at most one built-in behaviour and any number of plain names (C (a)). The first set (D (a)), with what each drives:
  - `TestInfo` (exists): `sindri test`, retries ([0103](0103-sindri-flaky-test-attempts.md)), cached when passing.
  - `CheckInfo`: a verdict that is not a test (lint, format check, type check, drift checks); cached, parallel; replaces `ci=` tags as what CI and `scripts/validate.ts` run (`sindri run --provides CheckInfo --affected`, `sindri test --affected`).
  - `FixInfo`: writes into the source tree (`fmt`, `sync`, `buf_generate`, `release_config`); run sequentially, never in CI.
  - `PublishInfo` (deploy folded in): changes the outside world; never matches a wildcard (replacing the `manual` tag), dry-run is first-class. `npm_publish` declares it today as a plain name.
  - `ServeInfo`: never finishes and owns the terminal (`//apps/draupnir:dev`); never matches a wildcard.
  - "build" is the absence of a behaviour. Probe and benchmark wait for a need.
- **Attribute-dependent rules are split** (B (a)): `bun_fmt` with `check #true` becomes `bun_fmt_check`, and the same for `roc_format`, `zig_fmt`, `rust_fmt`, `buf_generate` and `release_config`, so one rule has one declaration. This lands with `CheckInfo`/`FixInfo`.
- **`--kind` is deprecated** (E (b)): it still works and warns, naming the replacements (`--provides PublishInfo` for `npm_publish`, `--provides ReleaseAssetInfo`, declared by `release_asset` now, and `sindri test` or `--provides TestInfo`). It is removed once the platform scripts have switched. `kind()` stays in the query language as a question about rule names.
- **Tags** keep only free-form selection metadata (owner, tier, path-derived keys). `manual`, `ci=...` and `all-packages` are behavioural and go once the built-ins above replace them.
- **Effects as rules** (issue section 5, planned). Deterministic work is an action; a release or deploy is a run target a rule defines that ships only an artefact an action built and validated, does one thing to one target, and takes policy (whether, which version, approval) as input. Selecting what to publish is `query`'s job (`--provides PublishInfo`), not a script loop. A generic "upload to a GitHub release" rule over `release_asset` (shaped like `npm_publish`) replaces `native-attach.mjs` and the upload half of `sindri-prebuilt.mjs`; `native-build.mjs` mostly dissolves once `release_asset` owns the version check. Release planning (release-please, tag-to-commit binding, the runner matrix) and the CI disk caches stay outside Sindri.
- **Benchmark.** `cold-query-provides` (`query --provides DefaultInfo //...`, matching every fixture target, so it measures the declaration reads and the per-target filter) and `warm-test-select` (`test --allow-empty //...` on a settled fixture without tests: no rule may be evaluated) join the gate. A base binary that rejects `--provides` skips the scenario, which the comparison shows as new in head.

## Alternatives rejected

- **Categories as a vocabulary in `WORKSPACE.kdl`**, mapping workspace names onto built-in behaviours: the owner chose providers; a second list beside the rules drifts from them.
- **Reading providers from evaluation** (as 0101 did): `query` and `--affected` would evaluate rules, which the owner ruled out.
- **A second Wasm export** (`sindri_providers()`, called once per compiled module and cached like the compile key): answering a query cold would need `roc build` of every rule in the universe (seconds), so selection would not be parse-only.
- **A manifest in `rules_dir`** (one KDL file listing each rule's providers) or a doc comment in the rule: parse-only too, but nothing ties it to the code; the literal is compiled, type-checked and checked against every result.
- **A declaration that depends on literal BUILD.kdl attributes** (B (b), `When("check", "CheckInfo", "FixInfo")`): no BUILD.kdl edits, but Sindri would grow a declaration language and `check` could never use `select`.
- **"May provide" declarations** (a superset): selection would return targets that do not provide X, and `sindri test` would have to evaluate again to know.
- **Several behaviours per rule with a precedence** (C (b)): the behaviours conflict (cached or never, wildcard-matching or not), so a precedence would hide a rule that is two things.
- **Removing `--kind` now** (E (a)) would break the platform's publish and native-build scripts; deprecating `kind()` too (E (c)) loses a harmless rule-name question.
- **Naming the literal `providers` or `provides`:** `provides` is a Roc keyword, and `providers` shadows the `Output` field that rules destructure (a warning `roc check` fails on).

## Consequences

- Every rule changed, so every target misses the evaluation memo and every rule recompiles once; `--affected` marks everything (rules are a global input). Action keys do not change.
- A new rule must declare its providers, and a stub rule in Sindri's tests starts with a declaration line (`wat_fixture.declared`, `withMatchingDeclaration`).
- `sindri test //...` no longer evaluates, ingests or compiles anything for targets that are not tests.
- Selecting by provider reads one rule source per distinct rule in the universe; plain selectors without `--provides` read none.
- Follow-up issues: the built-in behaviours beyond `TestInfo` and the rule splits; retiring `manual`, `ci=...` and `all-packages` and what `scripts/validate.ts` reduces to; the GitHub release upload rule and publish selection in `query`; and, for the platform project, switching `publish-npm.mjs`, `native-build.mjs` and `native-plan.mjs` off `--kind`.

## Links

- [#526](https://github.com/mimiskelda/hoddmimir/issues/526); decisions [0031](0031-sindri-affected-bun-lockfile.md), [0057](0057-sindri-affected-all-packages-tag.md), [0097](0097-sindri-keep-going.md), [0099](0099-sindri-query-expressions.md), [0101](0101-sindri-test-command.md), [0103](0103-sindri-flaky-test-attempts.md).
- `apps/sindri/src/loader/rule_decl.zig`, `src/engine/rule_decls.zig`, `selection.zig`, `query.zig`, `pipeline.zig`; `libs/roc/build-rules/platform/Rule.roc` (`check_providers`); `apps/sindri/bench/scenarios.ts`.
- [`apps/sindri/README.md`, "Providers"](../../apps/sindri/README.md#providers).
