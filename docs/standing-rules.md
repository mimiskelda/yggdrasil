# Standing rules

Every agent working in this repository follows these rules, including a worker dispatched here from another repository: it follows these rules, not its home repository's. They change only by pull request.

## Merging

- Local checks gate merges ([0086](decisions/0086-local-checks-gate-merges.md)). A worker squash-merges its own pull request after a clean run of `bun scripts/validate.ts` on the branch rebased on `origin/main`. It pastes the summary the script prints (the commands run and their results) into the pull request description, and validates again after any later rebase or change.
- A change that can affect Sindri's performance (the launcher `sindri`, `apps/sindri`, `libs/zig`, `libs/roc/build-rules`) gets the benchmark before merging: `gh workflow run on-pull-request.yaml --ref <branch>`. It merges only when the `Sindri performance gate` passes.
- A worker asks the owner before dispatching any other CI run, and asks for one for Linux-specific changes, native-build changes (Sindri, release asset rules, `build.zig`), toolchain pins, Sindri's toolchain or sandbox code (the macOS job, `on-toolchain-change.yaml`), workflow changes, and Rust changes that only Linux can check because its actions have no network (the Rust rules, the crate store, a new crates.io dependency with a build script or proc macro; [`CONTRIBUTING.md`](../CONTRIBUTING.md#validation)). It merges such a change only after that run passes.
- Fix forward. A break on `main` is fixed by a new pull request.
- A pull request body says `Closes #<N>` for the issue it finishes.

## Attribution

- Commit messages end with `Co-Authored-By: Claude Fable 5.2 <noreply@anthropic.com>`.
- Pull request bodies end with `🤖 Generated with [Claude Code](https://claude.com/claude-code)`.

## CI cost

- No workflow runs on pull request events, and a merge to `main` runs only the release pipeline. Pull request checks, the benchmark and the macOS toolchain job run only when dispatched ([0086](decisions/0086-local-checks-gate-merges.md)). Never add a `pull_request` or per-merge trigger without the owner.
- Workflows run on GitHub-hosted runners (`ubuntu-24.04`, `ubuntu-24.04-arm`, `macos-15`). Dispatched checks run on Linux x64 only: no native build matrix. Check native builds locally on darwin instead ([`CONTRIBUTING.md`](../CONTRIBUTING.md#validation)).
- Check the daily backstop's last run (`gh run list --workflow on-schedule-main.yaml --limit 1`) before starting work, and file an issue for a failure.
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
