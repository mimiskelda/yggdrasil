# 0084. CI reads and writes the Draupnir remote cache with two tokens; release, benchmark and end-to-end jobs stay off it

- Status: Accepted
- Date: 2026-11-30

## Context

Draupnir, Sindri's remote cache, is deployed at `https://draupnir.mimiskelda.dev` (#200). CI's runners start with an empty `.sindri/`, so every pull request re-runs every cached action its selection needs (package tests, type checks, lint, compiles), even when main already ran them. Issue #198 asks CI to use the cache, and to decide whether pull requests get read-only or read-write access. The owner decided that CI reads and writes Draupnir in every job where that shortens it.

Draupnir refuses requests without a token. Its rate limits are per token name (decisions [0027](0027-draupnir-fan-out-limits.md) and [0070](0070-sindri-find-missing-blobs-budget.md)), and each action result records its writer's name. No CI job on main ran the checks ([0042](0042-sindri-sync-resolver-disk.md)), so nothing on main filled a cache. Sindri read only the endpoint and the token from the environment; the transport (`grpc-web`, which Draupnir needs) and the instance name were flags. Those flags are refused by `sindri query` and `sindri sync`, so one exported setting could not stand in for them.

## Decision

- **Two write tokens, `ci-main` and `ci-pr`,** in the repository secrets `DRAUPNIR_TOKEN_CI_MAIN` and `DRAUPNIR_TOKEN_CI_PR`. Pull request runs (`pull_request` events) get `ci-pr`. Runs of main's code (pushes to main, and the checks the release pipeline dispatches on the release PR) get `ci-main`. Either can be revoked alone, each has its own rate-limit budget, and the `writer` metadata tells their results apart. Fork and Dependabot pull requests get no secrets, so they build everything locally and still pass.
- **One instance name, `ci`,** for both tokens, so a pull request reuses what main uploaded and the reverse. Developers use the default instance; their machines are not CI's sandboxed runners, and the remote key's host os and arch would keep a Mac's results from Linux CI anyway.
- **Sindri reads `SINDRI_REMOTE_CACHE_TRANSPORT` and `SINDRI_REMOTE_INSTANCE_NAME`** like `SINDRI_REMOTE_CACHE`: the flag wins, `--remote-executor` ignores them, and an invalid transport fails the command instead of falling back to gRPC. `.github/actions/setup-sindri` takes a `remote-cache-token` input. When it is non-empty, the action exports the four variables to the job, so every later `./sindri` command uses the cache without a flag.
- **Jobs that use the cache:** the repository checks (`reusable-ci.yaml`): pull requests, the dispatched release PR run, and a new `checks` job on every push to main (`on-push-main.yaml`). That job runs every `ci` target on main's head to fill the cache for the next pull requests, and newer pushes cancel it. It is mostly cache hits, because the merged pull request uploaded the same actions. The checks write each step's `SINDRI_PROFILE_JSON` and put the counters in the job summary (`setup-sindri/profile-summary.mjs`).
- **Jobs that do not:**
  - *Release and native builds* (`reusable-native-build.yaml`: the release assets, Sindri's hash and release builds, the release-candidate check). A shipped binary is built from source on the release runner, never downloaded from a cache that pull request runs can write. A cache entry poisoned by one pull request run would otherwise ship to every user.
  - *The Sindri benchmark* (`sindri-bench`). It times Sindri, and a network hit would time Draupnir. `apps/sindri/bench/main.ts` also drops every `SINDRI_REMOTE_*` variable from the environment it gives Sindri, so a developer shell with the cache set cannot skew it.
  - *The Draupnir end-to-end job*. It runs against Miniflare; its test sets its own endpoint and transport and drops the exported ones.
  - *The npm publish job*. It holds the npm token, and its tests are few.
  - *release-please's config check, the macOS toolchain job and the sync resolver fill*. They run run targets and `sindri sync`, which have no remote-cacheable actions to gain.
- **Sindri's gated live cache test is keyed on `SINDRI_TEST_REMOTE_CACHE`, not `SINDRI_REMOTE_CACHE`.** The `zig_test` rule passes `SINDRI_*` into `//apps/sindri:test`, so the exported endpoint would otherwise run the live test against Draupnir in CI and in every developer shell that sets it.

## Alternatives rejected

- Read-only for pull requests (the issue's other option): main's results would still be reused, but a pull request's actions would upload nothing. The next pull request touching the same package, or the push to main after the merge, would re-run them. The owner chose read and write.
- One shared CI token: it could not be revoked for pull requests alone, and it would merge main's and pull requests' rate budgets and `writer` names.
- Separate instance names for main and pull requests: a pull request could then not reuse main's results, which is the point.
- Repeating `--remote-cache-transport=grpc-web --remote-instance-name=ci` on every `./sindri` call in the workflows: `query` and `sync` reject the flags, the actions' scripts call Sindri too, and every new step would have to remember them.
- Release binaries from the cache: faster releases, but a cache entry poisoned by a pull request run would ship to users.
- GitHub Actions OIDC instead of stored tokens (Draupnir's plan, decision 7): it needs a verifier in the Worker, and the tokens are enough until then.

## Consequences

- A same-repository pull request can write action results that main's runs then reuse. That is a trust decision: pull request authors are collaborators. A bad entry is found by its `writer` and deleted, or the instance name is changed for a clean action cache (hoddmimir's Draupnir README, "Tokens").
- Main gains one Linux checks job per push. It costs little when the merged pull request already filled the cache, and more after a change to a widely used input, such as `bun.lock` or a toolchain pin.
- The tokens are minted with `//apps/draupnir:mint-token` and their entries live in the prod stack's `tokens` secret (hoddmimir's Draupnir stack README, "Tokens"). Rotating one means a new entry, `pulumi up`, then `gh secret set`.
- Run targets (`zig_test`, the whole-tree `hermetic #false` checks) are not actions and still run every time. The cache shortens only the cached actions and the builds those targets depend on.

## Links

- Issue #198; Draupnir #200; Sindri project #345.
- `.github/actions/setup-sindri/action.yml`, `.github/workflows/reusable-ci.yaml`, `.github/workflows/on-push-main.yaml`, `.github/workflows/on-pull-request.yaml`.
- [`apps/sindri/README.md`, "Remote cache"](../../apps/sindri/README.md#remote-cache); [`CONTRIBUTING.md`, "Remote cache"](../../CONTRIBUTING.md#remote-cache).
