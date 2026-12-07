# 0231. The macOS toolchain job runs on main only, and workers run it locally

- Status: Accepted
- Date: 2026-12-07

## Context

[0221](0221-ci-on-every-branch-push-gates-merges.md) made the macOS toolchain job (`reusable-macos-toolchains.yaml`, `macos-15`) run by itself on every branch push that touched one of 19 paths, and made `Required checks` wait for it. On 2026-12-07:

- The job took 13 to 17 minutes. Two runs of that day, split by their logs: setup 37 s and 44 s; the launcher compiling Sindri (ReleaseFast, no prebuilt binary for a branch's source hash) 4 min 30 s and 5 min 45 s; `//libs/zig/curl:zig-cache` and `:c-libs` (curl, mbedtls, nghttp2, every run from scratch, with `:sindri` beside them) 3 min 37 s and 5 min 25 s; the `//apps/sindri:test` action that `./sindri run` builds first (every Sindri test, about 640, 2 to 3 min of it running them) 3 min 18 s and 3 min 38 s; the filtered run the arguments after `--` start (43 tests in 4 to 5 s, after compiling curl again for the host run and the test binary) 1 min 23 s and 1 min 46 s. Total 13 min 28 s and 17 min 20 s, of which 2 to 3 min run tests and the rest compiles. The job used no remote cache and no saved launcher binary.
- GitHub's free plan runs at most five macOS jobs at a time. With six or seven workers pushing, the jobs queued 5 to 10 minutes, and two were cancelled after 15 minutes with "The job was not acquired by Runner of type hosted even after multiple attempts", turning `Required checks` red on pull requests whose code never ran.

The owner decided on 2026-12-07 to run the job on `main` only, with workers running the same tests on their Mac before pushing, and to make the job faster.

## Decision

Decided by the owner, 2026-12-07:

- **Off branches.** `on-pull-request.yaml` no longer runs the macOS job; its `macos` plan output and path list are gone, and `Required checks` no longer needs it. This supersedes the macOS half of 0221's "path-filtered jobs run by themselves" and its "The macOS job's paths".
- **On main.** `on-push-main.yaml` runs it on every push to `main`, beside the checks and the release pipeline.
- **Locally.** Workers develop on darwin arm64. A change that affects `//apps/sindri:test` passes `./sindri run //apps/sindri:test -- -Dtest-filter=toolchain -Dtest-filter=Sandbox` locally before it is pushed.

Worked out for this change:

- **Every push to main, no path filter.** With the caches below a push that leaves Sindri's sources alone gets the launcher binary from the Actions cache and the curl libraries and the full test action from Draupnir, so the job costs about its setup and the uncached filtered run. Main sees a handful of pushes an hour, well inside the five-job limit, and a run on every push also catches drift outside the sources (the runner image, the toolchains the tests download).
- **A failure on main opens an issue.** No one watches `main` runs and the repository had no convention for a failing one. `macos-toolchains-report` runs when the job fails or is cancelled and comments on the open issue titled "macOS toolchain tests fail on main", or opens it, naming the commit and the run. It uses the job's `GITHUB_TOKEN` with `issues: write`, no secret.
- **No path list.** The 19-path list approximated the inputs of the tests the two filters select by name. Those tests drive the scheduler, pipeline, IR and affected computation, not only `toolchains.zig` and the sandbox, so any file of the test binary can break them, and a hand-kept list lags behind (0221 already had to add three files). The honest set is the inputs of `//apps/sindri:test`, which Sindri computes: `bun scripts/validate.ts` runs the macOS tests on darwin when `./sindri query --affected //apps/sindri:test` names the target (or the query fails), and always with `--all` or `--native`. `main` needs no list because it runs every push.
- **Faster.** The job passes the `main` Draupnir token (`DRAUPNIR_TOKEN_CI_MAIN`, instance `yggdrasil`) the way the other `main` jobs do ([0084](0084-draupnir-cache-in-ci.md)), so the curl libraries, `:sindri` and the full test action come from the cache when their inputs are unchanged. It restores and saves the launcher's binary cache in the Actions cache, keyed by `./sindri --launcher-hash`, so the ReleaseFast compile happens once per Sindri source hash. The filtered run stays uncached: the arguments after `--` still make it run the real toolchain installs and the real sandbox in the workspace on every run. There is no macOS prebuilt binary per source hash (only per release), so `compile-deps: always` stays.
- **Expected time.** A push that leaves Sindri unchanged: setup and the filtered run, about 2 to 3 minutes. A push that changes Sindri: the launcher compile (4.5 to 6 minutes), `:sindri`, and the full test action still run, about 9 to 10 minutes. The first run after this change fills both caches and takes as long as before.

## Alternatives rejected

- **Narrowing the path list only:** fewer branch runs, but every run still competes for five macOS runners with every other worker, a queued or unacquired job still turns `Required checks` red, and the list stays a guess at the test binary's inputs.
- **Keeping the job required and relying on reruns:** a rerun waits in the same queue and the 15-minute acquisition timeout recurs under load; each one costs a worker 15 to 30 minutes and an orchestrator round trip for a failure in no code.
- **Paid larger runners or self-hosted macOS runners:** ruled out by [0218](0218-ci-on-github-hosted-runners.md): free GitHub-hosted runners only, no `pull_request` triggers.
- **`./sindri test //apps/sindri:test` instead of `run` with filters:** one run of the full suite, cacheable, but a cache hit would skip the real toolchain installs; the uncached filtered run is the point of the job.
- **Calling `zig build test` directly instead of Sindri:** skips the launcher compile, but builds and tests Zig outside Sindri, which the repository does not do.
- **An `actions/cache` of the Zig cache:** the launcher's ReleaseFast compile of Sindri is one compilation unit that changes with every Sindri change; caching would save only its C libraries, about a minute, for a large cache entry. Left for the follow-up below.

## Consequences

- No branch waits for a macOS runner, and `Required checks` no longer fails for an unacquired macOS job.
- A darwin regression can reach `main`; the worker's local run is the gate, and the issue on `main` is the backstop. A fix is a new pull request.
- `bun scripts/validate.ts` on darwin takes longer for a change that affects Sindri's tests; the full test action is usually already cached by its affected tests step.
- A push to `main` that changes Sindri still takes 9 to 10 minutes on macOS, over the 5-minute goal: the launcher's ReleaseFast compile (no macOS prebuilt per source hash), the debug `:sindri` and test binary compiles, and the full test action that `run` builds before the filtered run. Shortening it (a macOS per-hash prebuilt, a filtered test target with no full action, reusing the c-libs prefix in the host run) is hoddmimir issue 1064 (Sindri, hoddmimir issue 345).

## Links

- [0221](0221-ci-on-every-branch-push-gates-merges.md), [0218](0218-ci-on-github-hosted-runners.md), [0084](0084-draupnir-cache-in-ci.md).
- `.github/workflows/on-pull-request.yaml`, `on-push-main.yaml`, `reusable-macos-toolchains.yaml`; `scripts/validate.ts`; `AGENTS.md`, `CONTRIBUTING.md` (Validation), `docs/standing-rules.md`.
