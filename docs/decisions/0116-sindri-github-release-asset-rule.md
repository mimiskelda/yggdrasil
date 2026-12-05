# 0116. Effects as rules: a GitHub release asset upload rule, and publish selection in query

- Status: Accepted
- Date: 2026-12-02

## Context

[0109](0109-sindri-rule-declared-providers.md) set the line for effects ([#526](https://github.com/mimiskelda/hoddmimir/issues/526), section 5): deterministic work is an action; a release or deploy is a run target a rule defines, shipping only an artefact an action built and validated; one effect does one thing to one target; selecting what to publish is `query`'s job; policy (whether, which version, approval) is passed in, never decided by a rule. [0114](0114-sindri-built-in-behaviours.md) made `PublishInfo` a built-in behaviour: wildcards skip it unless the selection asks for it by provider, and `sindri run --dry-run` sets `SINDRI_DRY_RUN=1` for publish run steps.

The native release assets were still uploaded by platform scripts: `.github/actions/native-attach/native-attach.mjs` (Regent's assets to the `regent-v<version>` release) and the upload half of `sindri-prebuilt.mjs` (Sindri's to `sindri-prebuilt-<hash>`). `native-build.mjs` checked the release version against `apps/regent/package.json`, and `publish-npm.mjs` and `native-plan.mjs` selected targets with `--kind` ([#537](https://github.com/mimiskelda/hoddmimir/issues/537)).

## Decision

- **`github_release_asset`.** A run target declaring `PublishInfo` over exactly one `release_asset` dep. `sindri run` runs that dep first (build, smoke tests, format and architecture check), then the step checks the asset against its `.sha256` and uploads both files to one existing release with `gh release upload`, and checks the release lists them. Policy is passed after `--`: `--tag` (required), `--version`, `--clobber`, `--dry-run`. It never creates, edits or publishes a release, and never computes a tag. Under `SINDRI_DRY_RUN=1` it runs every check that needs no network and prints the upload instead of calling `gh`. `//apps/regent:release-upload` and `//apps/sindri:release-upload` are its targets; nothing runs them yet.
- **One asset per run.** Each native runner uploads the asset it built (`--os`/`--arch` pick it, as for `release_asset`), instead of one job uploading the three platforms after downloading artifacts. Checking that a release has every platform is release planning and stays with the platform scripts.
- **The version check moves into the rules.** `release_asset` takes an optional `version_from` (a package-relative JSON file and field, like `smoke_test`'s `expected_output_from`); it fails when the version is missing and writes it to `<asset>.version`. `github_release_asset` requires `--version` for such an asset, requires it to equal the recorded version, and requires the tag to end with `-v<version>`. Regent's `release_asset` sets `version_from "package.json"`; its `smoke-version` test already ties the binary to that file. Sindri embeds no version and needs only `--tag`. With this, `native-build.mjs --mode check` is `sindri run --os --arch //apps/regent:release-asset`, and release mode is `sindri run --os --arch //apps/regent:release-upload -- --tag regent-v<v> --version <v>`.
- **`ReleaseAssetInfo` carries the asset.** It was a field-less marker; it now has `path` and `version_file` (`platform/Release.roc`), which the upload rule reads.
- **A publish rule re-exports the provider of what it ships.** `github_release_asset` re-exports `ReleaseAssetInfo` and `npm_publish` re-exports `NpmPackageInfo`, so selection tells the kinds of publish apart by provider, with no new names and no `kind()`:
  - npm publishes of some scopes: `sindri query --provides PublishInfo 'provides(NpmPackageInfo, //libs/ts/result:all + //apps/regent:all)'` (was `--kind npm_publish //<scope>:all ...` in `publish-npm.mjs`);
  - release assets to build: `sindri query --provides ReleaseAssetInfo --tags native=release` (was `--kind release_asset --tags native=release` in `native-plan.mjs`/`native-build.mjs`); the wildcard still hides the upload targets, which carry `ReleaseAssetInfo` too, because the query does not ask for `PublishInfo`;
  - release asset uploads: `sindri query 'provides(PublishInfo, provides(ReleaseAssetInfo, //...))'`.
  The pull request shows these return what the `--kind` loops return on today's tree.
- **`--kind` naming a publish or serve rule asks for its targets**, as `--provides` does. Since 0114, `--kind npm_publish //<scope>:all`, which `publish-npm.mjs` runs in the release pipeline, matched nothing; the deprecated flag keeps working until the platform scripts switch.

## Alternatives rejected

- **One upload of every platform from a single job** (as `native-attach.mjs` does): the job would ship artefacts downloaded from other jobs, not ones an action of this run built and validated, and one target would do three things.
- **Creating the release in the rule** (as `sindri-prebuilt.mjs` creates `sindri-prebuilt-<hash>`): which release exists, its commit and whether it is a prerelease are release planning, so they stay outside Sindri.
- **The rule computing the tag** from the release-please config: policy is passed in.
- **Checking the version in the upload by reading `package.json` itself**: the asset would not say which version it was built from, and every publish rule would need to know where a project keeps its version.
- **New plain provider names** (`NpmPublishInfo`, `GitHubReleaseInfo`): names that only exist to be selected, where re-exporting the shipped artefact's provider says the same and stays true by construction.
- **Selecting npm publishes by subtraction** (`provides(PublishInfo, S) - provides(ReleaseAssetInfo, S)`): any future publish rule would leak into npm publishing.
- **A dry run that asks GitHub whether the release exists**: it would need a token, and `--dry-run` is used locally without one.

## Consequences

- `release_asset`, `npm_publish` and the platform changed, so every target misses the evaluation memo once and `--affected` marks everything.
- `dist/release-assets/` gains `regent-<os>-<arch>.version`. `native-build.mjs` and `native-attach.mjs` copy and upload named files only, so releases run as before until the platform switches.
- The platform project switches `native-attach.mjs`, the upload half of `sindri-prebuilt.mjs`, `native-build.mjs`, `native-plan.mjs`, `publish-npm.mjs` and `rc-versions.ts` to the rule and the queries; then `--kind` can be removed.
- The upload runs `gh` from the host `PATH`; it is not a pinned toolchain.

## Links

- [#537](https://github.com/mimiskelda/hoddmimir/issues/537), [#526](https://github.com/mimiskelda/hoddmimir/issues/526); decisions [0109](0109-sindri-rule-declared-providers.md), [0114](0114-sindri-built-in-behaviours.md).
- `libs/roc/build-rules/github_release_asset.roc`, `release_asset.roc`, `npm_publish.roc`, `platform/Release.roc`; `apps/sindri/src/engine/selection.zig`; [`libs/roc/build-rules/README.md`](../../libs/roc/build-rules/README.md).
