# 0121. Sindri retires the behavioural tags: providers select tests and checks, markers drive `--affected`

- Status: Accepted
- Date: 2026-12-02

## Context

[0109](0109-sindri-rule-declared-providers.md) made providers the one way to say what a target is, and [0114](0114-sindri-built-in-behaviours.md) added the built-in behaviours (`TestInfo`, `CheckInfo`, `FixInfo`, `PublishInfo`, `ServeInfo`). Three tags still changed what Sindri or the repository did with a target: `manual` (wildcards skip it), `ci=always|affected` (what the local suite and CI run, and whether `--affected` may narrow it) and `all-packages` ([0057](0057-sindri-affected-all-packages-tag.md): `--affected` attributes a Bun lockfile change in any package to it). The owner decided that providers are the one mechanism: the behavioural tags go, and free-form tags (owner, tier, path-derived keys, `native=`) stay as selection metadata ([#536](https://github.com/mimiskelda/hoddmimir/issues/536)). Selection and `--affected` must stay parse-only and fast.

## Decision

- **No reserved tags.** Every tag must be declared in `WORKSPACE.kdl`. A BUILD.kdl that still uses `manual`, `all-packages` or a `ci=` tag fails with a message naming what replaced it.
- **`manual`** is replaced by the named-only behaviours of 0114: every former `manual` target is a `bun_deploy` (stack `pulumi` targets, `//stacks/services/category-game:deploy`), except `//infra/cloudflare/zone-security:verify`, a read-only probe, which becomes a plain `bun_run` (owner's answer 1 (a)): `sindri test` and `sindri check` never pick it, a bare `sindri run //...` runs it like any other `bun_run`.
- **Built-in markers.** Two provider names `--affected` reads from the rule declaration (`declared_providers`, parse-only, through the same per-process cache as `--provides`). They are not behaviours: a rule declares them beside at most one behaviour.
  - `AllPackagesInfo` replaces `all-packages`: a Bun lockfile or root manifest change reaches the target whichever package's dependencies changed. `bun_install` declares it (`//:install`).
  - `WorkspaceInfo`: the target reads workspace files no `srcs` can list, so `--affected` always selects it (and its dependents), whatever changed; `--output=json` lists them as `workspace_targets`. Declared by the whole-tree check rules `bun_lint_workspace`, `bun_fmt_check_workspace` and `bun_check_workspace` (split out of `bun_lint`, `bun_fmt_check` and `bun_check`, which are now always cached actions and reject `hermetic` with a message naming the split rule) and by `release_config_check`.
- **`ci=` is replaced by `TestInfo` and `CheckInfo`.** What the local suite runs reduces to `./sindri sync --check`, `./sindri test --affected --allow-empty //...` and `./sindri check --affected --allow-empty //...`; `--all` drops `--affected`. The former `ci=always` targets stay covered (owner's answer 2 (c), the hybrid): `//:lint`, `//:fmt-check`, `//:check` and `//:release-config-check` declare `WorkspaceInfo`; `//:test-actions`, `//:test-stacks`, `//:test-workflows` and `//proto:breaking` list their inputs as `srcs` globs and deps and are selected by them. `//:test-rust-ci-tags` and `scripts/rust-ci-tags.ts` are deleted: a Rust check is selected by its rule's provider, so it cannot be left out.
- **`//:test` is removed** with `bun_test`'s whole-repository mode (answer 3 (a)); `./sindri test //...` runs every package's tests, cached. Otherwise `sindri test` would run it beside every package test.
- **`run_test`** (`run_binary`'s attributes, `TestInfo`) carries the four output checks that were `run_binary` targets tagged `ci` (ELF headers, the Rust toolchain probe, the Cargo crate store fixture); `//libs/rust/cross-fixture:release-asset-check` keeps that release asset (and its format check) under `sindri test`.
- Tests and checks that were never tagged `ci` are now run (answer 4 (a)): the `infra/**` package tests and checks, and the native smoke tests of Regent and Sindri.
- **Globs start at their literal directories.** A `srcs` glob walks only beneath its leading segments without glob syntax, and no deeper than its segments reach unless it has `**`, so a root-package glob such as `.github/workflows/*` reads one directory instead of the whole tree.
- The benchmark gained `affected-query` (`query --affected=HEAD //...` after one source edit in a git fixture), so `--affected`, which now reads rule declarations, is measured.

## Alternatives rejected

- **`hermetic #false` means always affected**: `hermetic` is a rule attribute Sindri does not interpret, and `//libs/zig/sync-rust:sync-test` is uncached yet selected exactly by its inputs.
- **Precise `srcs` globs for the whole-tree lint, format and type checks** (answer 2 (b)): globs over most of the tree slow `--affected`, and a glob that misses a file type is a silent gap.
- **A marker on every whole-tree rule, including the tests** (answer 2 (a)): the action tests, the stack conventions test, the workflow test and `buf breaking` have listable inputs.
- **A list of always-run labels in `WORKSPACE.kdl` or `validate.ts`**: a second source of truth beside the rule declaration, what 0109 rejected.
- **One marker for both "every package" and "always"**: `//:install` would run on every change instead of on dependency changes.
- **Keeping `//:test` as a rule without `TestInfo`**, or with it (answers 3 (b), (c)): a test that `sindri test` must not run, or one that duplicates every package test.
- **Excluding the native smoke tests from the local suite with a tag** (answer 4 (b)): they are tests; the cost is reported instead.

## Consequences

- Every BUILD.kdl lost its `ci=` tags; a new package's tests and checks need nothing to be run by the local suite and CI.
- `bun scripts/validate.ts` runs the infra package targets and, when they are affected, the native smoke tests, which build the Regent and Sindri release binaries; the pull request records the wall time before and after.
- The workflows select with `sindri test` and `sindri check` ([#582](https://github.com/mimiskelda/hoddmimir/issues/582), platform), which landed first because the benchmark job needs the checks job.
- A changed BUILD.kdl also affects the targets that list it in `srcs` (`//:test-stacks` checks every stack's). A deleted file that only a cross-package glob matched selects nothing, because globs are expanded against the current tree ([#610](https://github.com/mimiskelda/hoddmimir/issues/610)).
- `--affected` reads the declarations of the rules in the roots' graph when no global input changed (the same small files `--provides` reads).
- [0057](0057-sindri-affected-all-packages-tag.md)'s tag is superseded by `AllPackagesInfo`; its attribution rule is unchanged.

## Links

- [#536](https://github.com/mimiskelda/hoddmimir/issues/536), [#582](https://github.com/mimiskelda/hoddmimir/issues/582); decisions [0109](0109-sindri-rule-declared-providers.md), [0114](0114-sindri-built-in-behaviours.md), [0057](0057-sindri-affected-all-packages-tag.md), [0031](0031-sindri-affected-bun-lockfile.md), [0086](0086-local-checks-gate-merges.md).
- `apps/sindri/src/loader/rule_decl.zig` (`Marker`), `src/engine/selection.zig` (`narrowToAffected`), `src/loader/target_tags.zig` (`retired_tags`), `src/loader/fs.zig` (`walkScope`); `libs/roc/build-rules/bun_*_workspace.roc`, `run_test.roc`, `platform/Target.roc`; `scripts/validate.ts`.
