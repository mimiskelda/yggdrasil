# 0220. The npm privacy guard can run once per release, and publishes of existing packages hold the lock briefly

- Status: Accepted
- Date: 2026-12-05

## Context

Every `npm_publish` run (`libs/roc/build-rules/scripts/npm-publish.ts`, [0007](0007-npm-package-actions.md)) checked, before its upload, that the repository and every package in the policy's scope listed in `release-please-config.json` were private, and checked all of them again after it ([0204](0204-build-rule-script-and-test-details.md)). Each check is one `gh api` call. With about 35 packages that is about 71 calls per publish, and measured in a consuming workspace's release the checks were about 90% of each publish's 35 to 48 s; packing, validating and `bun publish --dry-run` take well under a second. The script also held one lock across the whole publish, so concurrent publishes on one machine ran one at a time. This port carries over hoddmimir decision 0222 as far as it concerns the rule script; the release driver that uses the flags belongs to the consuming workspace.

## Decision

- **A release driver can run the guard once.** `--privacy-guard-record <nonce>` refuses if the failure marker exists, checks that the repository and every package are private, and records the result (nonce, repository, names, which packages already exist, time) in `privacy-guard.json` beside the lock. Nothing is uploaded.
- **A guarded publish trusts only that record.** With `--privacy-guard <nonce>` a publish skips the full pre-check but fails closed unless the record exists, has the same nonce and repository, covers every package the publish would otherwise check and is under six hours old; a record from a dry run that skipped the checks never authorizes a real upload. After its upload it confirms that its own package is private; a public result fails it and writes the marker.
- **The driver checks everything once more at the end.** `--privacy-guard-verify <nonce>` refuses unless it runs against the recorded repository (so a dry run without `GITHUB_REPOSITORY` cannot consume a checked record), checks the repository and every package again, writes the marker on failure and consumes the record.
- **A hand run is unchanged.** Without these flags the script checks every package before and after its upload and holds the lock throughout. The sibling re-check after each upload (0204) now applies to unguarded runs only; in a release the final check takes its place. `npm_publish.roc` is unchanged, because arguments after `--` reach the script.
- **The lock is narrowed where it is safe.** A new version cannot change the visibility of a package that already exists and was found private, so such a publish holds the lock only to read the marker and to write it on failure. A first publication's visibility is decided when the package is created, so it holds the lock for the whole publish.
- **The script prints the time of each phase**, so a release records where its time goes.

## Alternatives rejected

From hoddmimir decision 0222:

- A shared target every `npm_publish` depends on to run the guard: a run target cannot be a dependency, and a hand-run target would then depend on state outside its own run.
- An environment variable telling a publish to skip its checks: a stale variable in a shell would silently turn a hand run into an unchecked one. The nonce ties a publish to the record its driver made.
- Falling back to the full check when the record is missing: a broken driver would then look like a slow but working one. A guarded publish without a valid record fails.
- Keeping the per-package checks and only publishing concurrently: the lookups would still dominate, and the REST calls per release would hit GitHub's secondary rate limits sooner.
- Narrowing the lock for first publications too: if a new package's default visibility were public, several could leak before the first check.

## Consequences

- A guarded release's privacy guarantee rests on three checks instead of one per package: the record before any upload, each package's own check after its upload, and the final check. A sibling that turns public mid-release is caught at the end instead of at the next publish.
- The record lives in the lock directory (`NPM_PUBLISH_LOCK_DIR`), so a driver and its publishes must share it, as they already share the marker.
- A workspace pins a rules archive; it gets the flags from the first `build-rules` release that contains this change.

## Links

- hoddmimir decision 0222, from which this was ported
- [0007](0007-npm-package-actions.md), [0012](0012-npm-publish-skips-and-recovery.md), [0204](0204-build-rule-script-and-test-details.md), [0219](0219-publishing-the-rules-archive.md)
- `libs/roc/build-rules/scripts/npm-publish.ts`, `libs/roc/build-rules/npm-publish.test.ts`
