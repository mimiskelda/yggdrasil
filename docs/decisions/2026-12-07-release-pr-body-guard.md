# Guard the release PR body and the release tags

- Status: Accepted
- Date: 2026-12-07

## Context

Release PR #38 bumped `apps/sindri` to 3.0.0, `libs/roc/build-rules` to 4.0.0 and the three `libs/zig/plugin-<lang>` packages to 2.0.0. After it merged as 6a73276, the release pipeline's `release-please` job tagged only `sindri-v3.0.0`, its log reporting "Pull request contains releases, but not for component: build-rules" (and the same for each plugin), and the run was green. `rules-publish` and `plugins-publish` were skipped, and release-please then opened PR #69 proposing build-rules 5.0.0 and the plugins at 3.0.0, since it found no tag for the versions in the manifest.

release-please creates releases from the merged release PR's body. When it finds the merged PR it parses the body as HTML (`node-html-parser`), one `<details><summary>component: version</summary>` section per release, keeps each section's decoded text, writes the body back out (`PullRequestBody.toString()`, which does not re-escape) and parses that again. The footer of 8638236 (PR #54, the `sync-<lang>` to `plugin-<lang>` rename) wrote `plugin-<lang>-v<version>`, `<lang>` and `<version>` raw in a `BREAKING CHANGE:` note, which release-please copies into the body unescaped; the parser read them as unclosed elements and nested every later section inside them, so only `sindri: 3.0.0` came out. Escaping alone does not help: release-please escapes commit subjects as `&lt;lang&gt;`, but the first parse decodes them and the second parse breaks on them in the same way. A first repair attempt, with PR #38's body escaped once, confirmed it: the re-run tagged nothing new. Through release-please 17.6.0's own parse, write-back and parse, the original body yields one release, the body escaped once yields one, and a body whose notes are escaped twice yields all five, with notes equal to the committed CHANGELOG sections. The configuration was not the cause: components, `initial-version 2.0.0` and the stale `libs/zig/sync-*` manifest entries play no part in the parse.

## Decision

- **Repair, with the pipeline's own jobs.** PR #38's body was rewritten from the CHANGELOG sections committed in 6a73276, each escaped twice so that both parses keep all five sections and the release notes come out equal to the CHANGELOG; its label was set back from `autorelease: tagged` to `autorelease: pending`, a local `release-please github-release --dry-run` (17.6.0) showed all five tags at 6a73276, and the `release / release-please / release-please` job of run 47960185942 was re-run (`gh run rerun 47960185942 --job <job id>`). A re-run keeps the run's commit, 6a73276, so release-please created the four missing releases at the release commit (sindri's is reported as a duplicate and left alone), and the dependent `verify`, `rules-plan`, `rules-build`, `rules-publish` and `plugins-publish` jobs attached the same assets as on any release: their checks that the tag points at the checked-out commit hold. No tag or release was moved or deleted. release-please then found no user-facing commit since 6a73276 and left the bogus release PR #69 open, as it never closes one; it was closed by hand.
- **Guard the release PR before it merges.** `.github/actions/release-guard/release-guard.mjs release-pr` runs in a `release-pr` job of `on-pull-request.yaml` on the release-please branch only, and `Required checks` requires it. It reads the open release PR's body (or, when it overflowed, `release-notes.md` on the notes branch) and fails on any `<` that starts markup other than `<details>` and `<summary>`, raw or escaped once (`&lt;`, `&#60;`, `&#x3c;`), and on any configured package whose manifest version has no tag and no matching `component: version` section. A note like PR #54's footer now blocks the release PR instead of losing releases after the merge.
- **Report a lost release after it happens.** A `release-tags` job in `pipeline-release.yaml`, after `release-please`, fails the main run when a configured package's version in `.release-please-manifest.json` has no tag, so a release that release-please skips for any other reason no longer passes green.
- **The stale `libs/zig/sync-*` manifest entries stay.** release-please has no command to drop a manifest entry and writes the manifest only in release PRs; removing them would be a hand edit, which `AGENTS.md` rules out, and they are harmless: the guard and release-please ignore manifest paths that are not configured.

To fix a release PR the guard rejects, edit the merged pull request whose commit carries the note: put the corrected message between `BEGIN_COMMIT_OVERRIDE` and `END_COMMIT_OVERRIDE` in its description, with no angle brackets (or each `<` written as `&amp;lt;`), and let the next run on `main` rebuild the release PR.

## Alternatives rejected

- **A commit-message lint on every branch push:** it catches only footers written on branches, not notes already on `main`, and would flag `<T>` in commit bodies that never reach release notes. The release PR body is where the parse happens, so it is checked there.
- **Parsing with release-please's own parser in CI:** exact, but it adds release-please and `node-html-parser` as dependencies of the checks. The guard is stricter instead: any markup other than the two tags release-please writes, raw or escaped once, fails it.
- **Escaping the body once for the repair:** tried first; the round trip decodes it, so the re-run tagged nothing new and failed on the duplicate `sindri-v3.0.0`.
- **Creating the four releases by hand (`gh release create`) and uploading the assets:** possible, but the assets would not come from the jobs that build and check them on every release, and release-please would still hold PR #38 as untagged.
- **Dispatching `pipeline-release.yaml` on `main`:** it would run at `main`'s head, not 6a73276, and `rules-publish` and `plugins-publish` refuse a tag that does not point at the checked-out commit.

## Consequences

- A release PR whose body would lose releases cannot merge; the fix is a commit override on the merged pull request that wrote the note.
- A main run that leaves a manifest version untagged is red, though the publishing jobs for the releases that were created still run.
- A commit subject with `<word>` in it, which release-please escapes only once, also fails the release PR; its fix is the same commit override.
- The `sindri-v3.0.0` release notes, created from the broken parse, lost every `<word>` of the breaking-change note; the CHANGELOG is right, and the release was left as it is.

## Links

- PR #38 (release), PR #54 (8638236, the breaking-change footer), PR #69 (the bogus follow-up release PR, closed), run 47960185942 (attempts 2 and 3 are the repair).
- `.github/actions/release-guard/`, `.github/workflows/on-pull-request.yaml`, `.github/workflows/pipeline-release.yaml`.
