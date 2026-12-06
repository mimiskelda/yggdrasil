# 0086. Local checks gate merges; pull request CI runs on request, main gets a daily flex backstop

- Status: Superseded by [0221](0221-ci-on-every-branch-push-gates-merges.md)
- Date: 2026-11-30

## Context

CI on Blacksmith costs too much. Every pull request event started the repository checks, the title check, and, when their paths changed, the Sindri benchmark, the Draupnir end-to-end job and the macOS toolchain job; every merge started a full checks run on main ([0084](0084-draupnir-cache-in-ci.md)) and, for some paths, the sync resolver fill ([0061](0061-sync-resolver-disk-filled-on-main.md)) and the macOS job again. Workers already validate on darwin before pushing, and several run in parallel on one machine, where `//:test` and `./sindri sync --check` time out under load. The repository has no branch protection (it needs GitHub Pro), so nothing on GitHub requires a check: the gate is the standing rules. The owner decided on 2026-11-30 to move the checks to local runs and keep only what is required in CI, until Brokkr exists and he runs his own CI servers (#449).

## Decision

- **Local checks gate merges.** A worker merges after a clean run of `bun scripts/validate.ts` on the branch rebased on `origin/main`, and puts the commands and their results (the script prints them as a table) in the pull request description. "Wait for CI" is gone from the merge rule; the agy review rule is unchanged.
- **One run at a time per machine.** `scripts/validate.ts` re-executes itself under a kernel file lock (`lockf` on macOS, `flock` on Linux) on `/tmp/hoddmimir-validate.lock`, outside every worktree, so workers queue instead of timing each other out. The lock lives only in that script, not in Sindri or the `./sindri` launcher. It is a stopgap: it goes, in one commit, once Sindri runs actions on remote execution servers (Brokkr), where local contention disappears.
- **No workflow triggers on `pull_request`.** `on-pull-request.yaml` (checks, Draupnir end-to-end, Sindri benchmark and performance gate) and `on-toolchain-change.yaml` (macOS) run on `workflow_dispatch` on the branch; they keep their `on-*` names so that reversing this is a trigger change. The title check and the label workflow are deleted. The performance sign-off is unchanged in substance: the owner adds `perf-regression-accepted` and re-runs the gate job; a new benchmark run removes an earlier label. This supersedes, for pull requests, the automatic triggers of [0023](0023-sindri-benchmark-gate.md) (the benchmark on every pull request that changes Sindri, the label workflow re-running the gate), of hoddmimir decision 0049 (the end-to-end job), and the macOS job's path triggers.
- **Nothing per merge beyond the release.** `on-push-main.yaml` runs only the release pipeline. Its `checks` job ([0084](0084-draupnir-cache-in-ci.md), "Jobs that use the cache") and the push trigger of `on-sync-resolver-change.yaml` ([0061](0061-sync-resolver-disk-filled-on-main.md)) are removed (superseding those parts). The release pipeline no longer dispatches the pull request checks on the release-please PR after recording prebuilt Sindri binaries there (`sindri-pr-checks`): that ran a full checks job on most merges, and the `verify` job below checks what a release ships. The sync resolver fill stays dispatchable, and the backstop fills both disks (`reusable-ci.yaml`, `fill-disks`, which a dispatched run enables only on `main` or the release-please branch).
- **Releases are checked on Linux.** When release-please cuts releases, a `verify` job runs every `ci` check on the release commit, and npm publish, the native release build and the copy of Sindri's prebuilt binaries to the release wait for it. Runner time is spent when a release is cut, not on every merge.
- **A daily backstop on flex runners.** `on-schedule-main.yaml` runs every `ci` check on main's head once a day, plus the Draupnir end-to-end test and the Sindri benchmark when main changed what they cover since the last run. Its jobs run on Blacksmith flex scheduling (`;scheduling=flex` on the runs-on label: 40% cheaper, starts within 24 hours, no wait cap). It is skipped when main has not moved since its last successful run, and its concurrency group keeps at most one run waiting. The benchmark compares main with the head of the last finished backstop run, so a regression fails one run. The release pipeline and the dispatched pull request checks stay on on-demand runners.
- **A failed backstop reaches the owner and the platform orchestrator.** The repository has no pattern for opening an issue from a workflow, and no notification service is added: GitHub emails the owner on a failed scheduled run, and the platform orchestrator, which owns CI (Monorepo improvements), checks the backstop's last run (`gh run list --workflow on-schedule-main.yaml --limit 1`) before it dispatches work and files an issue for a failure.

## Alternatives rejected

- Blacksmith flex scheduling for the pull request checks: 40% cheaper, but a job starts up to 24 hours later, with no wait cap and no fall-back to an on-demand runner, and Blacksmith advises against it for checks someone waits on. A worker would wait a day to merge. Flex is used only for the backstop, which nobody waits on.
- Checks on every merge to main: the same cost the owner wants to cut, for a result that arrives after the merge anyway.
- No backstop at all: Linux would then be checked only when a release is cut, possibly weeks after the change that broke it. The owner chose a daily flex run (orchestrator message, 2026-11-30).
- A lock in Sindri or the launcher: the contention is a property of this machine's workflow, not of Sindri, and remote execution will remove it.

## Consequences

- No Linux coverage before merging: a Linux-only break shows up in the next backstop run (up to two days later with flex) or in a release's `verify`, which then holds back that release's publish. Workers ask the owner for a dispatched run for Linux-specific changes, native-build changes, toolchain pins and workflow changes.
- The checks are self-reported: nothing independent confirms a pull request's table, only the backstop afterwards.
- No automatic performance gate: a change that can affect Sindri's performance (the launcher, `apps/sindri`, `libs/zig`, `libs/roc/build-rules`) gets the dispatched benchmark before merging by rule; otherwise the backstop's benchmark catches it after the merge.
- The Draupnir end-to-end test runs only on request and in the backstop.
- The Draupnir cache gets fewer CI uploads, so dispatched runs hit it less.
- A failed `verify` leaves the release's tag and GitHub release without its npm package or native assets; the fix ships in the next release. Dispatching `publish-missing` would publish the unverified version, so it is for a publish job that failed after `verify` passed.
- How Blacksmith sticky disks behave on flex runners is not documented; the first backstop run shows it.
- Reversing this: when Brokkr runs the checks on owner-run CI servers, pull request triggers return (on those servers), the merge rule goes back to green CI, and the lock in `scripts/validate.ts` is deleted.

## Links

- #449; `docs/standing-rules.md` (Merging, CI cost); `CONTRIBUTING.md` (Validation)
- `.github/workflows/on-pull-request.yaml`, `on-schedule-main.yaml`, `on-push-main.yaml`, `pipeline-release.yaml`, `reusable-ci.yaml`
- `scripts/validate.ts`
- The flex scheduling terms (40% off, start within 24 hours, no wait cap or on-demand fall-back, not for checks someone waits on) are as relayed by the orchestrator from Blacksmith's documentation.
