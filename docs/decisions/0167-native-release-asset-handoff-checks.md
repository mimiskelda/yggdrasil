# 0167. Native release asset planning and attachment checks

- Status: Accepted
- Date: 2026-12-04

## Context

The native release workflow builds each project's binaries on three runners (`native-build`), plans which released projects get them (`native-plan`) and attaches them to the GitHub Release in one job (`native-attach`). These constraints were held in comments in `.github/actions/native-*/*.mjs` until [0160](0160-no-code-comments.md) removed them.

## Decision

- **Eligibility.** `native-plan.mjs` treats a released path as eligible when it is the package of a `release_asset` target tagged `native=release`. Targets tagged `native=prebuilt` (Sindri) are left out of the plan; `sindri-prebuilt.mjs` attaches their binaries to the release from the hash release instead ([0004](0004-sindri-prebuilt-binaries.md)). The asset prefix (`<project>-<os>-<arch>`) is the target's `asset_name`, the same name `native-build` and `native-attach` use.
- **Tag bound to the release commit.** The release tag is derived from the release-please config component and the post-release manifest version on the current checkout. The tag must exist and point at `HEAD`; otherwise the plan fails rather than attach assets to a stale or mismatched release.
- **Version.** In `release` mode `native-build.mjs` requires `--expected-version` to equal the project's `package.json` version, so a binary whose version cannot be tied to its release is never uploaded. A project without `package.json` (Sindri) embeds no version; the expected version is only reported back.
- **Handoff checks before the first upload.** `native-attach.mjs` checks that every expected asset is present, non-empty and matches its `.sha256` sidecar, and that the release exists and belongs to this repository. It then issues a single `gh release upload` and checks the release listing holds every asset. `--clobber` (replace assets of the same name, for an idempotent re-run) is an option the caller sets; the `native-attach` action does not, and `sindri-prebuilt.mjs` does.

## Alternatives rejected

- Attaching to whichever release the tag names without checking it points at `HEAD`: could attach assets to a stale or mismatched release.

## Consequences

- A re-run of the `native-attach` action against a release that already holds the assets fails; the Sindri publish step replaces them.
- [0116](0116-sindri-github-release-asset-rule.md) plans to move the per-asset checks into the `github_release_asset` rule.

## Links

- `.github/actions/native-plan/native-plan.mjs`, `.github/actions/native-build/native-build.mjs`, `.github/actions/native-attach/native-attach.mjs`
- [0116](0116-sindri-github-release-asset-rule.md), [0004](0004-sindri-prebuilt-binaries.md), issue #868
