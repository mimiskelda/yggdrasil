# 0114. Sindri's built-in behaviours: check, fix, publish and serve, and the split check-mode rules

- Status: Accepted
- Date: 2026-12-02

## Context

[0109](0109-sindri-rule-declared-providers.md) made providers the one way to say what a target is: every rule declares the exact provider names its targets carry, Sindri reads that literal without evaluating, and `--provides` selects by it. It planned a small closed set of built-in behaviours that Sindri acts on, with `TestInfo` the only one in place ([#535](https://github.com/mimiskelda/hoddmimir/issues/535)). The owner's choices from [#526](https://github.com/mimiskelda/hoddmimir/issues/526) stand: at most one built-in per rule and any number of plain names; the set is test, check, fix, publish (deploy folded in) and serve, "build" being the absence of one; rules whose behaviour depended on `check #true` are split in two; publish targets never match a wildcard without relying on the `manual` tag and dry-run is first-class; BUILD files stay declarative. Selection must stay parse-only and fast.

## Decision

- **The set.** `TestInfo`, `CheckInfo`, `FixInfo`, `PublishInfo` and `ServeInfo` (`loader/rule_decl.zig`, `Behaviour`). A declaration listing two is an error in both places that read it: Sindri when it reads the rule source (naming the rule and both providers), and the Roc platform's `Rule.run` (`Rule.check_behaviours`), whatever the input. Rules mark their results with `Target.as_check` / `as_fix` (like `as_test`).
- **CheckInfo**: a verdict that is not a test. Declared by the six `_check` rules and by `bun_lint`, `bun_check`, `roc_check`, `rust_clippy`, `buf_lint`, `buf_breaking` and `cargo_lockfile`. `sindri check [selectors]` is `sindri run` of the selected targets that declare it, and fails on a selection without one unless `--allow-empty` (owner's answer A (a)); it takes no `-- args`. There is no `sindri fix`. Hermetic checks are cached actions and run in parallel in the scheduler; checks that are workspace run steps run one after another like every run step, and running them concurrently is [#560](https://github.com/mimiskelda/hoddmimir/issues/560) (E (b): run steps share the workspace, so it needs its own change and benchmark).
- **FixInfo**: writes into the source tree. Declared by `bun_fmt`, `roc_format`, `zig_fmt`, `rust_fmt`, `buf_generate` and `release_config`. Fix targets are run steps, and `sindri run` runs run steps one after another.
- **The split.** `bun_fmt`, `roc_format`, `zig_fmt`, `rust_fmt`, `buf_generate` and `release_config` each became a fix rule and a `_check` rule (`bun_fmt "fmt-check" { check #true }` is now `bun_fmt_check "fmt-check" {}`), sharing their code through the platform modules (`Toolchain.format_target`, `Rust.rustfmt`, `Buf.generator`, `Bun.script_target`). Either rule given `check` fails with a message naming the right one, so a stale BUILD.kdl says how to fix itself. Target names did not change.
- **`bun_deploy` and `bun_serve`** (D (a)) take `bun_run`'s attributes (the code is `Bun.script_or_entry_target`) and declare `PublishInfo` and `ServeInfo`. Every stack's `pulumi` target and `//stacks/services/category-game:deploy` are `bun_deploy`, `//apps/draupnir:dev` is `bun_serve`; the stack targets keep their `manual` tag until [#536](https://github.com/mimiskelda/hoddmimir/issues/536). `//infra/cloudflare/zone-security:verify`, a read-only probe, stays `bun_run` with `manual`.
- **PublishInfo and ServeInfo are named-only** (B (a)). A wildcard pattern (`:all`, `...`, `*`, inclusion or exclusion) skips their targets exactly as it skips `manual` ones, unless the selection asks for the behaviour by provider (`--provides PublishInfo`, or `provides(PublishInfo, ...)` anywhere in a query expression): `sindri run //...` never publishes, and `sindri query --provides PublishInfo //libs/...` lists what a release would publish. To know which targets to skip, a selection with a wildcard reads the declaration of each distinct rule in its universe (about 45 small files here, once per process; a selection that only names targets reads none). A missing or malformed rule source hides nothing there, because its evaluation fails before anything runs.
- **Dry-run** (C (a): naming the target is the confirmation; there is no prompt). `sindri run --dry-run` puts `SINDRI_DRY_RUN=1` in the environment of every publish run step (and of no other step), and fails when the selection has no publish target. Each publish rule maps it onto its tool: `npm_publish` adds `--dry-run` to `scripts/npm-publish.ts`. A `bun_deploy` script must honour it itself and say so with `dry_run #true` on the target; without it the run step refuses a dry run (exit 2) before the script starts, so `--dry-run` never deploys for real. The stacks' scripts do not honour it yet ([#562](https://github.com/mimiskelda/hoddmimir/issues/562), [#563](https://github.com/mimiskelda/hoddmimir/issues/563)).
- **Serve.** A serve target never finishes, so a `sindri run` whose run steps include one and anything else fails before running any, and the workspace default timeout does not apply to it (its own `timeout` or its rule's still does).
- The `manual`, `ci=` and `all-packages` tags keep working; retiring them is [#536](https://github.com/mimiskelda/hoddmimir/issues/536).

## Alternatives rejected

- **Named-only without a way to ask by provider** (exactly `manual`'s semantics): selecting what to publish would need every label spelled out, which 0109 assigned to `query`.
- **A lenient wildcard that reads no declaration** (publish targets marked by a tag or a rule-name list instead): a second source of truth beside the declaration, which 0109 rejected for `--kind`.
- **Failing a plain wildcard selection on a missing rule source**: `query //...` used to need no rule; a target whose rule is missing cannot run anyway, so hiding nothing is safe and keeps queries working.
- **An interactive confirmation for publish targets** (C (b)): CI runs them non-interactively, so every caller would need `--yes`, and naming the target already says which one.
- **A `behaviour` attribute on `bun_run`** in place of `bun_deploy` and `bun_serve`: a declaration that depends on attributes, rejected with the split.
- **Trusting every `bun_deploy` script with `SINDRI_DRY_RUN`**: a script that ignores the variable would deploy for real under `--dry-run`; the rule fails closed instead.
- **`sindri fix`**: fix targets are few and named (`//:fmt`); a wildcard that rewrites the tree is not wanted.
- **Keeping `check` as an attribute and declaring `When("check", ...)`**: rejected in 0109 (B (b)).

## Consequences

- Every rule's source changed, so every target misses the evaluation memo once and `--affected` marks everything.
- `cold-query` now includes reading the used rules' declarations; the benchmark gate measures it (the fixture uses two rules).
- Platform-owned code names the split rules: `.github/actions/setup-sindri/compile-deps.mjs` (`NON_COMPILING_RULES` lacks `zig_fmt_check`) and `scripts/rust-ci-tags.ts` (does not recognise `rust_fmt_check`); both still pass, and are the platform project's to update ([#561](https://github.com/mimiskelda/hoddmimir/issues/561)).
- Hoddmimir decision 0020 describes a stack's `pulumi` target as a `bun_run` with the `manual` tag; it is now a `bun_deploy`.
- Until #536 drops `manual` from the stack targets, `--provides PublishInfo` with a wildcard does not list them (the tag still hides them).

## Links

- [#535](https://github.com/mimiskelda/hoddmimir/issues/535), [#526](https://github.com/mimiskelda/hoddmimir/issues/526), [#536](https://github.com/mimiskelda/hoddmimir/issues/536); decisions [0109](0109-sindri-rule-declared-providers.md), [0101](0101-sindri-test-command.md), [0097](0097-sindri-keep-going.md).
- `apps/sindri/src/loader/rule_decl.zig`, `src/engine/rule_decls.zig`, `selection.zig`, `query.zig`, `pipeline.zig` (`checkBehaviours`); `libs/roc/build-rules/platform/Rule.roc`, `Target.roc`; [`apps/sindri/README.md`, "Providers"](../../apps/sindri/README.md#providers).
