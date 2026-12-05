# 0061. A push to main that changes the `sync` resolver key fills its disk

- Status: Superseded by 0218
- Date: 2026-11-29

## Context

[0042](0042-sindri-sync-resolver-disk.md) writes the sync resolver disk only from the checks that `pipeline-release.yaml` dispatches on the release PR. Those run only after `sindri-record` pushes prebuilt binaries, so only after a Sindri change. After a change to `libs/zig/sync-typescript` alone, every pull request built the resolver module again (about 66 s) until the next such run (#332).

## Decision

`on-sync-resolver-change.yaml` runs on a push to `main` that touches a file `sync-cache.mjs` hashes into the key, the action or the workflow itself. It also runs on `workflow_dispatch` from `main`, to refill an evicted key. Its one job:

1. sets up Sindri. When the push also changes Sindri's sources, main's pipeline has not yet published a prebuilt binary for them, so the launcher compiles Sindri, reading the Zig C-dependency disk ([0022](0022-sindri-zig-c-cache-sticky-disk.md)). The release PR's checks would not cover this case: they run only when `apps/sindri` gets a release;
2. runs `./sindri sync --check`, which builds `//libs/zig/sync-typescript:wasm`;
3. only then mounts the disk through `.github/actions/sync-cache` with `commit: if-missing`, and fills it if it is empty.

Runs are queued, never cancelled: a run cancelled between mounting the disk and marking it complete would commit a partial disk. The disk is mounted after the build because a `commit: if-missing` disk is committed when the job ends. A failed build therefore leaves no empty disk for the key. `sync-cache.test.mjs` checks that the workflow's `paths` cover every file the key hashes.

## Alternatives rejected

- Dispatching the full checks (`on-pull-request.yaml`) from the main pipeline when the key has no disk: it runs every `ci` target for a 70 s build, and finding out whether the disk exists needs a job that mounts it.
- A step in the main pipeline on every push that probes the disk and fills it on a miss: a runner for every push to main, while the key changes only with the paths above.
- Mounting the disk before the build, as the checks job does: an empty disk would be committed for the key if the build failed, and no later run could fill it.

## Consequences

- The first pull request after a resolver change merges still misses if its checks mount the disk before this job has filled it.
- A push that touches `mise.toml` but not the Zig pin runs the job and rebuilds the module for nothing; the disk already holds the key.
- `PACKAGES` and `EXTRA_KEY_FILES` in `sync-cache.mjs` and the workflow's `paths` must change together; the test fails otherwise.
- A key evicted after 7 days unused stays empty until the next resolver change or a manual dispatch.

## Links

- #332, #324, [0042](0042-sindri-sync-resolver-disk.md); `.github/workflows/on-sync-resolver-change.yaml`, `.github/actions/sync-cache/`.
