# 0149. The per-push release jobs install only Bun and run their scripts without Sindri

- Status: Accepted
- Date: 2026-12-03

## Context

Every push to `main` runs the release pipeline's `release-please`, `sindri-plan`, `sindri-record` and `sindri-hash-upload` jobs. Measured over 2026-12-01..03 (#718), `release-please`'s drift check (`./sindri run //:release-config-check`) compiled Sindri on the 2-vCPU runner on the 33 of 86 pushes that changed Sindri's source hash (196 s median, ~380 runner-minutes a week, #719): no prebuilt binary exists for a hash until `sindri-hash-build` publishes it later in the same run. `setup-sindri` (~15 s: the whole mise toolchain, the launcher fetch) ran in three of these jobs, which use only Bun, `gh` and `git` (#721). `sindri-hash-upload` asked mise-action for `bun` (the unpinned stable release, not the pinned `http:bun` canary) and ran `mise exec`, which installs every missing tool in `mise.toml` first (8.8 s, six tools).

## Decision

- The drift check runs the command the `release_config_check` rule runs, `bun scripts/release-config.ts --check`, directly. The script imports only Bun built-ins, so it needs neither Sindri nor `bun install`.
- These four jobs install only the pinned Bun (`jdx/mise-action` with `install_args: http:bun`) and call it as `"$(mise which bun)"`, which installs nothing. `sindri-plan`'s `./sindri --launcher-hash` only hashes files with POSIX tools and needs no toolchain.
- `sindri-plan` stays a separate job: it must wait for `verify` and `sindri-publish` (its pruning must not race the publish copy), which run after `release-please`.

## Alternatives rejected

- Run the drift check after `sindri-hash-build`/`sindri-record`, so it finds the fresh prebuilt: release-please (which the check gates) would wait for a native build on every Sindri-changing push, and `sindri-plan` already depends on `release-please`.
- Run it with the previous `main` prebuilt: the launcher picks its binary by the checkout's hash; using another needs a second checkout or a new launcher override for a check that does not need Sindri.
- Run it only when its inputs change: it reads every project manifest under `apps/`, `libs/` and `infra/` (why its rule declares `WorkspaceInfo`), so a path filter would have to track the generator's discovery rules.
- Fold `sindri-plan` into `release-please`: see the ordering above.

## Consequences

- If `//:release-config-check` gains arguments or a different `script`, the step in `reusable-release-please.yaml` must follow; the local suite still runs the target.
- `sindri-publish` and `native-plan` (release runs only) keep `setup-sindri`.

## Links

- #718 (measurement), #719, #721.
- `.github/workflows/pipeline-release.yaml`, `.github/workflows/reusable-release-please.yaml`.
