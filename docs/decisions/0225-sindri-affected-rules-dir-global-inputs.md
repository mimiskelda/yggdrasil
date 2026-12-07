# 0225. `--affected` treats only a rules directory's evaluation inputs as global

- Status: Accepted
- Date: 2026-12-06

## Context

`--affected` marked every target affected when any file under `rules_dir` changed (`{rules_dir}/**` in the global inputs). In this repository that meant a change to the build rules' README, CHANGELOG, a `*.test.mjs` or a test fixture ran every check in CI. The rules context digest already hashes only what rule compilation reads: `.roc` files and `platform/targets/` (hoddmimir issue 794's work). Hoddmimir issue 798 asked for the same narrowing in `--affected`, provided every helper script a cached rule action runs reaches that action as a declared input.

An audit of every non-`.roc` file under `libs/roc/build-rules` found:

- Rule evaluation reads only `*.roc` files (rule sources, `platform/*.roc`, `platform/Rule.roc` for the protocol check) and the built host under `platform/targets/`, which is git-ignored and built from `platform/host.zig`. It reads no other file of the rules directory.
- Rule actions reach `scripts/` (`buf-generate.ts`, `buf-generate-routing.ts`, `npm-package-checks.ts`, `npm-publish.ts`) through the reserved `rule_scripts` toolchain mount ([0148](0148-sindri-rules-from-a-pinned-archive.md)), not through a declared dep. The whole directory is hashed into the toolchain digest of every action that requests `rule_scripts`, so the action cache sees a change, but no `srcs` or `deps` of the consuming target names those files, and which targets request the toolchain is known only after rule evaluation. Cached users: `buf_generate_check` and `npm_package`'s check; `buf_generate` and `npm_publish` use it only from `sindri run`.
- Every other file (`rule-script.mjs`, `rules-archive.ts`, the tests, `testdata/`, `tsconfig.json`, `release-please.json`, README, CHANGELOG) is a declared src of the target that reads it (`//:test-build-rules`, `//:test-rules-consumer`, `//libs/roc/build-rules:archive`, the Rust fixture targets), or is read only by a target whose rule declares `WorkspaceInfo` and so is always selected (`//:check`, `//:release-config-check`).

## Decision

- Under a workspace-local `rules_dir`, the global inputs are `{rules_dir}/**/*.roc`, `{rules_dir}/platform/host.zig`, `{rules_dir}/platform/targets/**` (git-ignored here, but a workspace may track a built host) and `{rules_dir}/scripts/**`. Any other file there is an ordinary package source: it affects the targets that own it, as anywhere else.
- `scripts/**` stays global because it is a toolchain, like a `mise.toml` pin: its consumers are found only by evaluating rules, and selection and `--affected` stay parse-only.
- Unchanged: a `rules_dir` outside the workspace or a `--rules-dir`/`SINDRI_RULES_DIR` override marks everything; a rules archive pinned in `WORKSPACE.kdl` has no files in the workspace, so its changes arrive as a pin change, which is a `WORKSPACE.kdl` change and marks everything.

## Alternatives rejected

- **Keep `{rules_dir}/**`:** every documentation or test edit to the rules runs every target in CI.
- **Only `.roc` and `platform/host.zig`, as the issue proposed:** a change to `scripts/` would no longer select a target whose cached action runs one of them through `rule_scripts`; the cache key would change but CI would skip the target. Latent here (only test fixtures use those rules), wrong in another workspace with a local `rules_dir`.
- **Declare each script as a dep of the targets that use it:** the scripts are not reached through declared deps at all; rules request the `rule_scripts` toolchain, and asking every BUILD.kdl to repeat that would duplicate what the rule already knows.
- **Affect only the targets whose actions request `rule_scripts`:** that needs each target's toolchains, which only rule evaluation yields; `--affected` must stay parse-only.
- **Match the rules context digest exactly (`.roc` and `platform/targets/`):** `platform/targets/` is git-ignored here and never shows in a diff; its source, `platform/host.zig`, does, so both are global.

## Consequences

- An edit to a rules README, CHANGELOG, test or fixture affects only the targets that list it.
- A new non-`.roc` file that rule evaluation reads, or a new kind of rule-provided mount, must be added to these global inputs.

## Links

- Hoddmimir issue 798; [0148](0148-sindri-rules-from-a-pinned-archive.md).
- `apps/sindri/src/engine/selection.zig` (`rulesGlobalInputs`), `apps/sindri/src/roc_host/rule_cache.zig` (`isRuleCompileInput`), `apps/sindri/src/engine/toolchains.zig` (`ruleScriptsDigest`).
