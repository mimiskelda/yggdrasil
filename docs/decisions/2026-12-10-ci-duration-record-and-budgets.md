# Record every CI job's duration, report it against a history and a budget

- Status: Accepted
- Date: 2026-12-10
- Supersedes: [0237-sindri-branch-checks-in-parallel-with-compile-caches](0237-sindri-branch-checks-in-parallel-with-compile-caches.md) (only "Each is saved by the job that compiled, on any branch": branches no longer save the Zig caches)

## Context

The owner asked why CI keeps getting longer. Nothing could answer with numbers: the benchmark gate measures Sindri's benchmark suite, not how long the repository's jobs take, so CI time could grow without anything failing.

Measured over all 570 retained runs (2026-12-05 to 2026-12-11; HM-284):

- `main` checks are flat (median 8.7 min, Spearman ρ +0.01), and pull request checks are falling (daily medians 9.8, 7.1 and 5.1 min on 12-08 to 12-10). The steady growth is in the jobs that compile and test Sindri on `main`: macOS rose in two steps, from 5.7 to 10.3 min at #32 and from 10.1 to 12.3 min at #122, and Linux arm64 rose from 4.7 to 5.5 min at #121. Release native builds doubled at #89.
- About 75% of commits change Sindri. The change category, cold caches (22 of 161 `main` checks runs, about +3 min) and the runner's CPU model explain more of the spread than the date does.
- The Actions cache was at its 10 GB limit and evicting entries after about two days. Branch-only Zig cache entries took 3.4 GB of it, and no other branch can read them.
- The macOS job had no Zig compile cache, and its launcher cache was keyed apart from the other jobs'. Linux arm64 skipped the Zig cache whenever the launcher's binary was ready, though the `//apps/sindri:test` run step still compiles with Zig.

## Decision

- **Record.** A `ci-durations` job (`reusable-ci-durations.yaml`, `.github/actions/ci-durations`) runs at the end of `on-push-main.yaml` and `on-pull-request.yaml`. It records each finished job of the run from the GitHub API: duration, queue time, every step's duration, and the step time grouped into runner, setup, work and teardown. It adds the Sindri profile of every step that writes one: action counts, executions, local and remote cache hits, and the execute phase. The checks, Linux arm64 and macOS jobs upload their profiles as `*-profile-<attempt>` artifacts. The run is classified by what it changed against its base: `sindri` when the benchmark's inputs changed (`inputs.pathspec`), `docs` when only Markdown or `docs/` changed, and `other` otherwise.
- **History.** `main` appends its own run and the merged pull request's last run, one JSON line each, to `history.ndjson` on the orphan branch `ci-durations`. The file keeps the last 2,000 runs. The branch was seeded with the 570 retained runs (without profiles). A push with `GITHUB_TOKEN` starts no workflow, and `on-pull-request.yaml` also ignores the branch.
- **Report.** Each run writes a table to its job summary: every job over a minute or with a budget, its phases, the median and 90th percentile of the last 20 successful runs of the same workflow and category, and its budget. Each pull request also gets the table as a comment, updated in place, the way the benchmark comment is.
- **Budgets.** `.github/actions/ci-durations/budgets.json` sets minutes per workflow, job and category. The values are the retained runs' 90th percentile, rounded up. A job over its budget gets a warning annotation and is marked in the report. The check **only reports**; making it block is the owner's choice (`report --enforce true` fails it). Until then, a budget is raised or lowered in a pull request that says why.
- **Cheap fixes in the same change:**
  - Only `main` saves the Zig caches. Branches restore `main`'s entries, which they can read, and no longer evict them.
  - Linux arm64 always restores the Zig caches.
  - The macOS job uses `sindri-compile-cache` (the launcher's shared directory, Zig caches, save) instead of its own launcher cache.

## Alternatives rejected

- **The Actions cache for the history** (a key per run, restored by prefix): entries are evicted after seven days without access, and the cache was already full. Two concurrent runs would each restore the same entry, and one record would be lost.
- **Artifacts:** they expire after at most 90 days, and comparing would mean downloading one artifact per run.
- **Writing the history from pull request runs:** branch runs keep `contents: read`. `main` records the merged pull request's last run instead, so the history holds one run per merged change.
- **One budget per job:** a docs-only push and a Sindri change differ by 3 to 10 times. A single budget would either never flag a docs run or always flag a Sindri run.
- **A relative threshold against the history only:** six days of history and ±3 min of cold-cache noise give an unstable baseline. The 90th percentile is shown as "above p90", but only the absolute budget flags a job.
- **Blocking now:** the budgets rest on six days of data, and the follow-ups (HM-285 to HM-293) will move them. The owner decides.

## Consequences

- CI time is now visible on every pull request, and the history shows a later regression to the commit that caused it.
- Each run gains one short job (checkout, Bun, a few API calls; well under a minute) and one small artifact per Sindri job.
- A branch's first Sindri compile on a runner CPU model that `main` has not seen takes about 2 more minutes, until `main` saves an entry for that model.
- The macOS launcher cache entries change key (`sindri-launcher-macOS-ARM64-*`), so its first run after this change compiles once.
- The history branch's commits come from `github-actions[bot]`; the branch is data, never merged.
- Follow-ups with measured savings, largest first:
  - HM-285: zig run steps re-run on a cache hit, 3 to 10 min.
  - HM-286: `main` re-executes its pull request's actions, about 7 min; an owner decision.
  - HM-287: the macOS job runs the full test suite before the filtered tests, 4 to 8 min.
  - HM-288: Sindri is compiled six to eight times per run.
  - HM-289: the Zig cache is never refreshed and is split by CPU id, 2 min on a miss.
  - HM-290: rule-level `--affected` and a split `//apps/sindri:test`.
  - HM-291: the benchmark's tree preparation.
  - HM-292: release builds doubled at #89 and #92.
  - HM-293: macOS jobs cancelled at 15 min.

## Links

- HM-284; HM-282 (plugins pre-built and then re-executed under `--ci`: about 4.5 of the release job `plugins-publish`'s 10.7 min, none in the checks job).
- `.github/workflows/reusable-ci-durations.yaml`, `.github/actions/ci-durations/`, the `ci-durations` branch.
- [0237](0237-sindri-branch-checks-in-parallel-with-compile-caches.md), [0231](0231-macos-toolchain-job-on-main-only.md), [0084](0084-draupnir-cache-in-ci.md).
