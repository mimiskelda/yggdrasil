# Standing rules

Every agent working in this repository follows these rules, including a worker dispatched here from another repository: it follows these rules, not its home repository's. They change only by pull request.

## Merging

- Green CI gates merges ([0221](decisions/0221-ci-on-every-branch-push-gates-merges.md); [2026-12-08-ci-is-the-gate](decisions/2026-12-08-ci-is-the-gate.md)). A worker pushes its branch, opens the pull request, waits for the required check `Required checks` to pass (`regent pr status --wait checks`), and squash-merges. It does not run the full local suite, the darwin native check or the macOS toolchain tests before pushing; while developing it runs only what it needs (`./sindri test --affected` or a single target). It rebases on `origin/main` only for a real conflict, never just because `main` moved, and never re-runs local suites after a rebase. Every push to a branch other than `main` starts the checks by itself: never dispatch them just to get a run. The release PR is the exception: the release pipeline dispatches its checks, and that run reports `Required checks` as a commit status, because a dispatched run's job checks never count for a pull request ([0223](decisions/0223-release-pr-required-check-as-commit-status.md)). Never push to the release-please branch to unblock it. `bun scripts/validate.ts` stays as an optional local tool, not a required pre-flight.
- A change that can affect Sindri's performance (the launcher `sindri`, `apps/sindri`, `libs/zig`, `libs/zig/build-rules`) gets the benchmark and its `Sindri performance gate` automatically; `Required checks` fails when it fails. A failed performance gate is reported to the owner, and the worker waits.
- The macOS toolchain and sandbox tests run on every push to `main`, never on a branch; a failure there opens or updates the issue "macOS toolchain tests fail on main" ([0231](decisions/0231-macos-toolchain-job-on-main-only.md)) and is fixed forward. Workers do not run them locally before pushing.
- A pull request's title, its commit subjects and `BREAKING CHANGE:` notes, and any commit override in its description carry no angle-bracket words: write `-jN`, `NAME.log` or "a glob". The `release-notes` job fails on them; after fixing a title or description, re-run the run's failed jobs (`gh run rerun <run-id> --failed`), since an edit starts no run ([2026-12-10-release-notes-checked-before-merge](decisions/2026-12-10-release-notes-checked-before-merge.md)).
- Fix forward. A break on `main` is fixed by a new pull request.
- A pull request body names the key of the issue it finishes, as Regent printed it ([Issues](#issues)). It needs no `Closes` line for that issue: Regent moves the issue the branch was started for (`regent branch add --issue`) forward as the pull request opens and merges (`regent issue sync`, `regent pr status`). A pull request that fixes one of the CI-managed GitHub issues below says `Closes #<N>` for it.

## Attribution

- Commit messages and pull request descriptions carry no Claude attribution: no `Co-Authored-By: Claude` trailer and no "Generated with Claude Code" line, whatever a tool's own defaults add ([`AGENTS.md`](../AGENTS.md)).

## CI cost

- No workflow runs on `pull_request` or `pull_request_target` events: the repository is public, and a fork's code must never run with its secrets. Pull request checks run on `push` to every branch except `main`, and every push to `main` runs every check beside the release pipeline ([0221](decisions/0221-ci-on-every-branch-push-gates-merges.md)). Never add a `pull_request` trigger.
- Workflows run on GitHub's free hosted runners (`ubuntu-24.04`, `ubuntu-24.04-arm`, `macos-15`). Pull request checks run on Linux x64 only: no native build matrix and no macOS job. The macOS and Linux arm64 jobs on `main` and the release pipeline's native builds catch platform breaks ([`CONTRIBUTING.md`](../CONTRIBUTING.md#validation)).
- Check main's last checks run (`gh run list --workflow on-push-main.yaml --branch main --limit 1`) before starting work. A failure there opens or updates its own CI-managed GitHub issue (see [Issues](#issues)); do not file another one. File a failure through Regent only when no CI-managed issue covers it.
- Never dispatch the release pipeline (`pipeline-release.yaml`) with `rebuild-sindri=true` without asking the owner.
- Never apply the `perf-regression-accepted` label. Report the `Sindri performance gate` regression (the benchmark comment) to the owner and wait ([`AGENTS.md`](../AGENTS.md)).

## Credentials and identifiers

- This repository is public. Tokens (the Draupnir tokens in the repository secrets, a personal cache token) come from the environment or the secrets store. Never print, log or commit them.
- Never commit a real account id, user name, email address or internal hostname. Use placeholders such as `123456789012` and `jdoe`.
- Never copy private details from other repositories into this one: name a private repository's decision records, issues or files in plain text, without linking or quoting what is not already public.

## Questions and completion notices

- A worker asks only for decisions that are the owner's to make: requirements, product choices, risky or irreversible steps. It batches them into one message with lettered options and a recommendation, and keeps working on anything the question does not block.
- A worker sends exactly one completion notice when it finishes, after the merge (or when it stops without merging), starting with `DONE <key>` or `STOPPED <key>` (`<key>` is its issue's key as Regent prints it, or its branch name when it has none), followed by the keys of the follow-up issues it filed and what is left for the owner. It does not wait for a reply.
- A worker files a follow-up issue for anything it deliberately leaves out ([Issues](#issues)), and names its key in its pull request.

## Issues

- A worker files, reads and comments on issues through Regent, which routes them to the tracker configured for this repository (`regent tracker show`): `regent issue add --body "<text>" "<title>"` from its worktree, `regent issue ls`, `regent issue show <key>` and `regent issue comment <key>`. It never calls a tracker's own CLI or API directly, such as `gh issue create`, whichever tracker is configured.
- The completion notice and the pull request name the key `regent issue add` prints. This repository is public: link the key only when the configured tracker is public too; when it is private, write the key in plain text, with no link, URL or other detail of the tracker.
- The exception is the CI-managed GitHub issues that workflows open or update themselves: "Repository checks fail on main", "macOS toolchain tests fail on main" and "Sindri tests fail on Linux arm64 on main". They stay on GitHub whatever tracker is configured; a worker comments on them or closes them with `Closes #<N>`, and never refiles them through Regent.
