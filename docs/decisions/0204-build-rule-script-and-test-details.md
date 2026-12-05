# 0204. Build rule scripts and tests: details of `smoke_test`'s exit status, `npm-publish.ts`, `buf-generate.ts`, the consumer test and its generated code

- Status: Accepted
- Date: 2026-12-04

## Context

The remaining rules in `libs/roc/build-rules`, the scripts under `scripts/` and the tests beside them are described in its README, in `proto/README.md` and in decisions [0007](0007-npm-package-actions.md), [0032](0032-buf-build-rules.md), [0116](0116-sindri-github-release-asset-rule.md), [0149](0149-release-push-jobs-run-bun-without-sindri.md) and [0159](0159-sindri-execution-platforms.md). A few smaller choices were recorded only in code comments, which [0160](0160-no-code-comments.md) removes. This record keeps them; it states only what those comments said, plus one scope choice for the comment ratchet that this cleanup needed.

## Decision

- **`smoke_test` rejects an `exit_code` with an exponent.** It must be a JSON integer, and `I64.from_str` also accepts a decimal exponent (`1e2`), so a value containing `e` or `E` is refused before parsing.
- **`npm-publish.ts` ignores a lock file that is already gone when removing it**, so an externally removed lock does not mask the primary failure.
- **`npm-publish.ts` re-checks the workspace siblings after the upload.** Once the upload is confirmed private, it checks again that no other package of the release became public while it was uploading: it fails closed after the upload too.
- **`npm-publish.ts` writes a private `package.json` into its working directory when there is none**, because `bun publish <tarball>` refuses to start without one even though it uploads the tarball. The stub is `private`, so it can never be published itself.
- **`buf-generate.ts` builds each `--build-plugin`'s workspace dependencies before `buf generate`**, because a plugin that runs from source still resolves its workspace dependencies to their built `dist/`, which a fresh checkout lacks.
- **`consumer.test.ts` drops the outer run's `SINDRI_*` variables except the launcher's tool overrides** (`SINDRI_ROC`, `SINDRI_ZIG`, `SINDRI_BUN`). The others belong to this workspace, not the consumer's; without `SINDRI_ROC` the launcher falls back to the mise shim, which refuses to run where this checkout's `mise.toml` is untrusted (CI).
- **The comment ratchet treats `libs/roc/build-rules/testdata/consumer/gen/` as generated code, like the root `gen/`.** It is the consumer workspace's committed `buf generate` output, and `consumer.test.ts` runs `//proto:generate -- --check` on it, so it must stay byte for byte what the generators write, comments included.

## Alternatives rejected

- Stripping the comments from the consumer's generated code: its drift check would fail.

## Consequences

- The consumer fixture's generated code is regenerated, never edited, like `gen/`; another generated tree outside `gen/` needs its own entry in `scripts/comment-ratchet.ts`.
- The `as PackageManifest` cast in `npm-package-checks.ts` `checkTarball`, which relied on `manifestProblems` having validated the manifest, is tracked in #991.

## Links

- `libs/roc/build-rules/smoke_test.roc`, `scripts/npm-publish.ts`, `scripts/buf-generate.ts`, `consumer.test.ts`, `testdata/consumer/gen/`, `scripts/comment-ratchet.ts`
- #911, #991
