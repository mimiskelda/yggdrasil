# 0195. Sindri remote executor and cache client details: one client action-cache lookup, missing-input statuses, sanitized server text, platform property order, batch response sizing and the upload tracker's epochs

- Status: Accepted
- Date: 2026-12-04

## Context

The code comments of Sindri's remote executor and cache client (`apps/sindri/src/remote/` `executor.zig`, `cache_client.zig`, `caching_executor.zig`, `upload_tracker.zig` and their end-to-end tests) recorded several choices that neither `apps/sindri/README.md` nor an earlier record ([0037](0037-sindri-remote-cache-client.md), [0070](0070-sindri-find-missing-blobs-budget.md), [0107](0107-sindri-remote-execution-stages.md), [0146](0146-sindri-remote-toolchain-launcher.md), [0159](0159-sindri-execution-platforms.md), [0193](0193-sindri-remote-wire-details.md)) states. Decision [0160](0160-no-code-comments.md) removes code comments, so they are written down here.

## Decision

1. **The client looks an action up once.** `RemoteExecutor.execute` does not call `GetActionResult`: the scheduler asks `checkCache` first, and on a miss the server looks the action up again itself unless `skip_cache_lookup` is set.
2. **Both missing-input statuses count.** REAPI reports missing inputs as `FAILED_PRECONDITION`; NativeLink reports it as the `Execute` call's own status when the `Action` blob itself is gone, instead of in the final `Operation`, and some workers (NativeLink's among them) report `NOT_FOUND` when a blob disappears while they fetch inputs. Either one starts the eviction check.
3. **Server text is sanitized.** A server's error message has its control characters replaced before Sindri prints it, so it cannot drive the terminal.
4. **Platform properties are sorted by name, then value.** `canonicalizeRuleOutput` does not sort by value, so sorting by value too encodes an action that repeats a property name exactly as it was encoded before execution platforms had properties.
5. **Batch sizes are measured on the response.** A `BatchReadBlobs` request carries the instance name and each digest; its response carries each digest and blob, so apart from the instance name it is the larger, and the size limit is checked against it. Each response entry also has a `status` the request cannot account for in advance; room is kept for an OK status (2 bytes).
6. **Large in-memory blobs use `ByteStream`.** A configured `BlobStore` (the HTTP blob path of gRPC-web caches) carries the blobs above `batch_blob_threshold`, except `InMemoryBlob`s (encoded protos), which always go through `ByteStream.Write`.
7. **A downloaded file is renamed into place.** `RemoteExecutor.downloadToFile` writes the blob beside its destination and renames it over it, so a concurrent reader never sees the destination missing or half-written, as `executor.materializeFile` does locally.
8. **A warning is one write.** The cache's warnings go out in one `writeAll`, because the writer may be shared by every worker (`progress.LockedWriter`).
9. **The upload tracker orders its answers.**
   - Each present blob holds the sequence number of this run's upload of it, or 0 when the remote CAS already held it, so `uploadedSince` can tell whether another action uploaded one of an action's blobs after its submission.
   - A claim with `force` bumps an epoch, and `markPresent` ignores a `FindMissingBlobs` answer older than it: an action that asked while the server still held a blob, and whose answer arrives after another action found the blob evicted and claimed it, does not mark it present again.
   - `claim` allocates its result before it claims anything, so a failed allocation cannot leave digests in flight with no owner.
   - When there is no memory to record a blob as present, it is only not remembered and is checked again next time.
10. **End-to-end test details.**
   - The toolchain probe action runs the bare `sindri-tc-probe` through the worker shell's `PATH` lookup, because the in-process worker, like `std.process.run`, would resolve a bare `argv[0]` against its own `PATH`.
   - The probe that changes directory runs in bash, because dash (`/bin/sh` on Debian and Ubuntu) drops an environment name such as `0_odd` before its `env` runs.
   - The other platform's fake toolchain archive is a shell script, so the in-process worker can run it on the test host.
   - NativeLink keeps an action that no worker matches queued, so the live test of an unmatched `ISA` ends at the client's deadline and asserts that the action reached `queued` and never `executing`.
   - The live remote cache test accepts a hit on its first build, since earlier runs may have filled the cache.

## Alternatives rejected

- A client `GetActionResult` inside `execute` as well as in `checkCache`: rationale not recorded beyond the duplicate lookup.
- Sorting platform properties by name only: it would change the encoding of actions that repeat a property name.
- Rationale for the other choices' alternatives not recorded.

## Consequences

- A remote miss costs one client lookup plus the server's own, which `skip_cache_lookup` (flaky-test retries) turns off.
- The tracker's epoch only keeps an older `FindMissingBlobs` answer from restoring a blob's presence after a forced claim. A blob the server evicts later still reads as present until an `Execute` reports inputs missing and the action checks every blob again.

## Links

- #900, the comment removal that moved these here
- `apps/sindri/src/remote/executor.zig`, `apps/sindri/src/remote/cache_client.zig`, `apps/sindri/src/remote/caching_executor.zig`, `apps/sindri/src/remote/upload_tracker.zig`
- `apps/sindri/src/remote/phase5_e2e_test.zig`, `apps/sindri/src/remote/cache_e2e_test.zig`
