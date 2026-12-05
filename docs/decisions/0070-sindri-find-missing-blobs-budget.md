# 0070. Sindri's remote cache uploads stay within Draupnir's FindMissingBlobs limit

- Status: Accepted
- Date: 2026-11-30

## Context

`CachingExecutor` ([0037](0037-sindri-remote-cache-client.md)) uploads each successful action on its own, and every upload started with one `FindMissingBlobs` call. Draupnir allows each token 20 `FindMissingBlobs` calls and 1000 requests in 10 s (hoddmimir decision 0017). A build that finished more than about 20 actions in 10 s got `RESOURCE_EXHAUSTED`. Since #238 that pauses the cache for 10 s instead of failing the build, but on a large build much of the cache traffic was lost to those pauses. Each upload sends one `FindMissingBlobs` (an action referencing more than 500 blobs is never uploaded), then a `BatchUpdateBlobs` or a blob `PUT` for whatever is missing, then `UpdateActionResult`. The outputs of an action that ran locally missed both caches, so the remote CAS usually lacks them anyway. `FindMissingBlobs` pays off mostly for large outputs that did not change while their action's key did.

## Decision

1. **Small actions skip `FindMissingBlobs`.** When an action's outputs total at most 64 KiB (`direct_upload_bytes`), `CachingExecutor` uploads all of them without asking which ones the cache lacks (`CacheClient.uploadAllBlobs`). Uploads are idempotent, and below this size resending a blob the cache already holds costs less than a round trip.
2. **A client-side budget for the rest.** Larger actions ask `FindMissingBlobs` only while a sliding window allows it: at most 16 calls in any 10 s (`CallWindow`, shared by every action of the build). The margin below 20 leaves room for the server's approximate per-location counters and for other clients of the same token.
3. **Out of budget, upload everything.** A larger action that finds the window full uploads all its blobs, as a small one does. Nothing waits and nothing is skipped.
4. **The #238 safety net stays.** A `RESOURCE_EXHAUSTED` or `429` that still arrives pauses the cache for 10 s and never fails the build.

No flag, no new failure mode, and no change to Draupnir.

## Alternatives rejected

- **Batching uploads across actions** (queue finished actions, send one `FindMissingBlobs` for several): it needs a background uploader or a flush at the end of the build, so a build would wait on uploads after its last action, and an interrupted build loses whatever was queued. It also adds shared state between executor threads. The two cheaper mechanisms keep each action's upload self-contained.
- **A token bucket that waits for a token:** an executor thread would block for up to 10 s, which a large build would notice. A bucket that skips the upload instead would lose cache entries, which is the problem this solves.
- **Skipping `FindMissingBlobs` for every action:** a 50 MB binary whose bytes did not change would be resent on every key change. The budget keeps the check where it saves the most bytes.
- **A higher Draupnir limit:** a server-side change in another project area; the client can stay within the current one.

## Consequences

- A build of many small actions sends no `FindMissingBlobs` at all; its uploads cost a `BatchUpdateBlobs` and an `UpdateActionResult` each, well within the 1000-request limit for builds finishing fewer than about 300 actions in 10 s.
- Beyond 16 large-output actions in 10 s, unchanged blobs may be resent. That costs upload bytes and R2 writes, not correctness.
- The budget is per build process. Several builds sharing a token can still exceed 20 together; they then fall back to the #238 pause.
- `RemoteExecutor` still calls `FindMissingBlobs` for every input upload, without a budget. It does not run against Draupnir, which has no `Execute`.

## Links

- Issue #308 (under #190, following #238); decisions 0017 (hoddmimir's), [0027](0027-draupnir-fan-out-limits.md) and [0037](0037-sindri-remote-cache-client.md).
- `apps/sindri/src/remote/caching_executor.zig`, `apps/sindri/src/remote/cache_client.zig`; the test "a build finishing many actions at once stays within the FindMissingBlobs rate limit" in `cache_e2e_test.zig`.
