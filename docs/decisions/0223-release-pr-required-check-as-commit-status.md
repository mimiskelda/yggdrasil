# 0223. The release PR's required check is reported as a commit status

- Status: Accepted
- Date: 2026-12-06

## Context

[0221](0221-ci-on-every-branch-push-gates-merges.md) gave the release PR its `Required checks` by having the release pipeline dispatch `on-pull-request.yaml` on `release-please--branches--main` (`workflow_dispatch`, `affected=false`), because release-please and `sindri-record` push that branch with `GITHUB_TOKEN`, which starts no workflow. The first release PR built that way, #12, could not be merged: its dispatched run passed on the head commit, which carried a successful `Required checks` check run from GitHub Actions (app 15368), yet the pull request showed no checks, its `statusCheckRollup` was null and its merge state was `BLOCKED`. The earlier release PR #10 had merged only because a human push to its branch started a `push` run.

GitHub's documentation ("Troubleshooting required status checks") states the cause: check runs created by workflow jobs count for a pull request only when the workflow run was started by `push`, `pull_request`, `pull_request_review`, `pull_request_target`, `deployment` or `deployment_status`; a `workflow_dispatch` run on the head branch never satisfies a required check, even on the same commit. Commit statuses are not subject to this rule.

An experiment confirmed the fix under `main`'s unchanged protection (`Required checks`, app 15368): a throwaway pull request (#13) whose only run posted a `Required checks` commit status with `GITHUB_TOKEN` and had no check run of that name went from `BLOCKED` to `CLEAN`. A status created with `GITHUB_TOKEN` is attributed to the GitHub Actions app, so it matches the app-bound required check.

## Decision

- In `on-pull-request.yaml`, the `Required checks` job of a run dispatched on `release-please--branches--main` also posts its result as a commit status with the context `Required checks` on the run's commit (`success`, or `failure` when a required job failed, was cancelled or did not run), linked to the run. The job gets `statuses: write`. Runs started by `push`, and dispatched runs on other branches, post no status.
- `release-pr-checks` is unchanged: it dispatches the checks on the release PR's head unless a run that was not cancelled already exists for it. A dispatched run uses the workflow at the dispatched ref, so a release branch built before this change (#12) runs the old workflow and posts no status; re-dispatching it would not help, and it is unblocked by the next rebuild of the branch on a newer `main` or by a push to it.
- Branch protection, the required check and every other part of 0221 are unchanged. This amends only 0221's release PR part.

## Alternatives rejected

- **Pushing the release branch with a credential whose pushes start workflows** (a GitHub App installation token or a deploy key, given to release-please and `sindri-record`): its push runs would satisfy protection as ordinary branch pushes do, but it needs a new long-lived secret that only the owner can create and rotate, with write access to the repository's contents, while the commit status needs nothing beyond `GITHUB_TOKEN`.
- **Creating a `Required checks` check run through the Checks API from the dispatched run:** a check run created with `GITHUB_TOKEN` lands in a GitHub Actions check suite for the same `workflow_dispatch` event, so nothing shows it would count where the job's own check run does not; the commit status was shown to.
- **Changing the required check** (a different context, or any source instead of app 15368): it weakens protection, since any token able to post statuses could then satisfy it, and the fix works without it.
- **`pull_request` or `pull_request_target` triggers, or `repository_dispatch`:** the first two run a fork's code in this public repository ([0221](0221-ci-on-every-branch-push-gates-merges.md)); `repository_dispatch` runs on the default branch, not on the release PR's head, and its job checks are likewise not counted.
- **Leaving it to a human push (`gh pr update-branch`):** that is the manual step this change removes.
- **Re-dispatching for a head whose dispatched run left no status:** the re-dispatched run would use the same old workflow from that head, so it would post nothing and be dispatched again on every pipeline run.

## Consequences

- A release PR as release-please and `sindri-record` leave it gets an accepted `Required checks` with no manual step.
- The status is posted by the run's last job, so the pull request shows `Required checks` only when the run ends, not while it runs.
- A failed dispatched run leaves a `failure` status, and the pipeline does not dispatch again for that commit: re-run the failed jobs (`gh run rerun <run-id> --failed`), whose `Required checks` job then posts a new status that replaces it. If someone pushes to the release branch by hand, the `push` run's check run counts as on any branch.

## Links

- [0221](0221-ci-on-every-branch-push-gates-merges.md); release PRs #10 and #12; probe pull request #13.
- [Troubleshooting required status checks](https://docs.github.com/en/pull-requests/how-tos/merge-and-close-pull-requests/troubleshooting-required-status-checks).
- `.github/workflows/on-pull-request.yaml`, `pipeline-release.yaml`; `docs/standing-rules.md`; `CONTRIBUTING.md` (Validation, Releases).
