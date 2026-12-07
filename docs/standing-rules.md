# Standing rules

Every agent working in this repository follows these rules, including a worker dispatched here from another repository: it follows these rules, not its home repository's. They change only by pull request.

## Merging

- Green CI gates merges ([0221](decisions/0221-ci-on-every-branch-push-gates-merges.md)). A worker rebases its branch on `origin/main`, pushes it, opens the pull request, waits for the required check `Required checks` to pass (`regent pr status --wait checks`), and squash-merges. Every push to a branch other than `main` starts the checks by itself: never dispatch them just to get a run. The release PR is the exception: the release pipeline dispatches its checks, and that run reports `Required checks` as a commit status, because a dispatched run's job checks never count for a pull request ([0223](decisions/0223-release-pr-required-check-as-commit-status.md)). Never push to the release-please branch to unblock it. `bun scripts/validate.ts` is an optional local pre-flight before pushing; its summary is not needed in the pull request.
- A change that can affect Sindri's performance (the launcher `sindri`, `apps/sindri`, `libs/zig`, `libs/roc/build-rules`) gets the benchmark and its `Sindri performance gate` automatically; `Required checks` fails when it fails. A failed performance gate is reported to the owner, and the worker waits.
- A change that affects Sindri's tests (`//apps/sindri:test`: Sindri's sources, its Zig libraries, `build.zig`, the toolchain pins in `WORKSPACE.kdl`), its toolchain or sandbox code above all, passes the macOS toolchain and sandbox tests locally on darwin before it is pushed: `./sindri run //apps/sindri:test -- -Dtest-filter=toolchain -Dtest-filter=Sandbox` (`bun scripts/validate.ts` runs them when the change affects `//apps/sindri:test`, and with `--native` or `--all`). Branch CI no longer runs them; the macOS job runs on every push to `main`, and a failure there opens or updates the issue "macOS toolchain tests fail on main" ([0231](decisions/0231-macos-toolchain-job-on-main-only.md)).
- Fix forward. A break on `main` is fixed by a new pull request.
- A pull request body says `Closes #<N>` for the issue it finishes.

## Attribution

- Commit messages end with `Co-Authored-By: Claude Fable 5.2 <noreply@anthropic.com>`.
- Pull request bodies end with `🤖 Generated with [Claude Code](https://claude.com/claude-code)`.

## CI cost

- No workflow runs on `pull_request` or `pull_request_target` events: the repository is public, and a fork's code must never run with its secrets. Pull request checks run on `push` to every branch except `main`, and every push to `main` runs every check beside the release pipeline ([0221](decisions/0221-ci-on-every-branch-push-gates-merges.md)). Never add a `pull_request` trigger.
- Workflows run on GitHub-hosted runners (`ubuntu-24.04`, `ubuntu-24.04-arm`, `macos-15`). Pull request checks run on Linux x64 only: no native build matrix and no macOS job. Check native builds and the macOS toolchain tests locally on darwin instead ([`CONTRIBUTING.md`](../CONTRIBUTING.md#validation)).
- Check main's last checks run (`gh run list --workflow on-push-main.yaml --branch main --limit 1`) before starting work, and file an issue for a failure.
- Never dispatch the release pipeline (`pipeline-release.yaml`) with `rebuild-sindri=true` without asking the owner.
- Never apply the `perf-regression-accepted` label. Report the `Sindri performance gate` regression (the benchmark comment) to the owner and wait ([`AGENTS.md`](../AGENTS.md)).

## Credentials and identifiers

- This repository is public. Tokens (the Draupnir tokens in the repository secrets, a personal cache token) come from the environment or the secrets store. Never print, log or commit them.
- Never commit a real account id, user name, email address or internal hostname. Use placeholders such as `123456789012` and `jdoe`.
- Never copy private details from other repositories into this one: name a private repository's decision records, issues or files in plain text, without linking or quoting what is not already public.

## Questions and completion notices

- A worker asks only for decisions that are the owner's to make: requirements, product choices, risky or irreversible steps. It batches them into one message with lettered options and a recommendation, and keeps working on anything the question does not block.
- A worker sends exactly one completion notice when it finishes, after the merge (or when it stops without merging), starting with `DONE #<issue>` or `STOPPED #<issue>`, followed by the follow-up issues it filed and what is left for the owner. It does not wait for a reply.
- A worker files a follow-up issue for anything it deliberately leaves out, and names it in its pull request.
