# Check release notes on the pull request, before merge

- Status: Accepted
- Date: 2026-12-10
- Supersedes: [2026-12-07-release-pr-body-guard](2026-12-07-release-pr-body-guard.md) (its rejection of a commit-message lint on branch pushes)

## Context

Release PR #123 (Sindri 7.0.0, build-rules 8.0.0, plugins 4.0.0) could not merge: its `release-pr` job rejected three pieces of markup that three merged pull requests had put into it. PR #132's squash subject read `-j` followed by `N` in angle brackets, and the `BREAKING CHANGE:` notes of PR #151 and PR #173 named a log file and a glob the same way. Each was fixed after the fact with a commit override on the merged pull request, as [2026-12-07-release-pr-body-guard](2026-12-07-release-pr-body-guard.md) prescribes. Nothing checked the text before merge, so three such notes landed in one day and the release waited on them.

The earlier record rejected a commit-message lint because it would miss notes already on `main` and flag markup in commit bodies that never reach release notes. The first point stays true, and the release PR guard still covers it. The second is avoided by checking only the text release-please copies: subjects and `BREAKING CHANGE:` notes.

The repository squash-merges with `squash_merge_commit_title: COMMIT_OR_PR_TITLE` and `squash_merge_commit_message: COMMIT_MESSAGES`. The squash commit's subject is the only commit's subject, or the pull request title when there are several commits, and its body is the branch commits' messages. A `BREAKING CHANGE:` note reaches the release notes from a commit message, not from the pull request description; the description matters only when it holds a commit override, which release-please reads in place of the commit. In PR #151's squash commit, the note came from the first of its two commits, and release-please ended it at the paragraph's blank line.

## Decision

- A `release-notes` job in `on-pull-request.yaml` runs `.github/actions/release-guard/release-guard.mjs pull-request` on every branch push except the release-please branch, and `Required checks` requires it. It checks the open pull request's title, the subject of a branch's only commit and every `BREAKING CHANGE:` or `BREAKING-CHANGE:` paragraph in the commits since the merge base. When the description holds a commit override, it checks the override's subjects and notes instead of the commits. It uses the guard's own `strayMarkup`, so the job and the release PR's `release-pr` job cannot disagree.
- Its error names the text, the markup and how to fix it: reword without angle brackets (for example `-jN`, `NAME.log`, "a glob"), amend and force-push a commit, or edit the title or override and re-run the failed job.
- The job waits for `checks`, so a pull request opened right after the push usually exists by the time it reads the title. Without an open pull request it checks the commits only.
- No `pull_request` trigger is added, so editing a title or a description starts no run: [`docs/standing-rules.md`](../standing-rules.md) bans `pull_request` and `pull_request_target` triggers. After such an edit the worker re-runs the run's failed jobs (`gh run rerun` with `--failed`), or the job's own run when it had passed, and the error says so.

## Alternatives rejected

- **A `pull_request` trigger with the `edited` type:** it would re-check every title and description edit, but the standing rules ban `pull_request` triggers in this public repository, and its check would sit outside the push run that reports `Required checks`.
- **Checking `BREAKING CHANGE:` notes in the pull request description:** with `COMMIT_MESSAGES`, the description does not become the commit, so this would check the wrong text and miss notes that are in the commits.
- **Checking every commit subject:** only one subject reaches the release notes: the only commit's, or the pull request title. With several commits, the others stay in the squash body, where release-please does not read them.

## Consequences

- A title or note with angle-bracket markup fails `Required checks` before merge instead of blocking the next release PR.
- A title edited after a passing run is not re-checked until the job runs again. The standing rule asks workers to re-run it, and the release PR guard still catches anything that slips through.
- The fix for a note already on `main` stays the commit override on the merged pull request.

## Links

- Release PR #123; PR #132 (74bc1c9), PR #151 (15fefb9), PR #173 (d4f2d2b), each given a commit override.
- `.github/actions/release-guard/`, `.github/workflows/on-pull-request.yaml`.
