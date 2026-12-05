# 0037. Sindri remote cache client: a wrapping executor keyed by local digest and host platform

- Status: Accepted
- Date: 2026-11-29

## Context

`sindri build --remote-cache=<url>` runs actions locally, reuses results that other machines uploaded, and uploads its own. Its server is Draupnir, whose wire contract is decision [0027](0027-draupnir-fan-out-limits.md) (superseding [0013](0013-draupnir-wire-contract.md)); this record covers only the client's choices, from the plan in #190. The plan's goals: a warm cache rebuilds with zero actions executed, and an unreachable, slow or misbehaving cache never fails a build. Before this, `--remote-executor` was the only remote mode. Sindri's local action digest (`computeActionDigestWithToolchains`) covers the host platform only for actions that use a toolchain, and macOS has no sandbox, so an action there can pick up host tools.

## Decision

1. **A wrapping executor.** `CachingExecutor` (`apps/sindri/src/remote/caching_executor.zig`) wraps the local `SandboxExecutor`. It shares the action-cache and blob calls with `RemoteExecutor` through the extracted `CacheClient` (`cache_client.zig`).
2. **The cache key.** The REAPI action digest is the SHA-256 digest of a small canonical blob: `sindri-remote-cache-key`, then `v1`, the host os, the host arch and the 64-character hex of the local action digest, each followed by a NUL byte except the last (`cacheKeyBlob`). The os and arch use Zig's spelling (`linux`/`x86_64`, `macos`/`aarch64`). The plan's reason: without the platform, a laptop result could be served to Linux CI. The instance name is not in the key; it reaches the server as the request's `instance_name`, which scopes action results. Changing the key layout means bumping `cache_key_version`, which orphans every older entry.
3. **Local first.** In cache mode the scheduler looks up the local `ActionCache` before the remote one. Other modes keep the remote-first order.
4. **Eager download on a remote hit.** Every output goes into `LocalCas`, digest-checked, before the hit is reported, so downstream local actions run unchanged. The hit is then written to the local action cache. A missing or corrupt blob, a non-zero exit code, or outputs that differ from the declared ones turn the hit into a miss. Stdout and stderr are neither fetched nor uploaded, because a cache hit does not replay them.
5. **The cache never fails a build.** A failed lookup, download or upload warns once and the action runs locally. After three consecutive failures the cache is off for the rest of the run. A permission-denied upload turns uploads off for the run and warns once. A rate-limited call does not count as a failure; it pauses the cache for Draupnir's 10 s `retry-after` (#238).
6. **The token comes from the environment only; uploads are on by default.** `SINDRI_REMOTE_CACHE_TOKEN` is sent as `authorization: Bearer` and is never a flag or logged. With a token Sindri reads and writes; `--no-remote-cache-upload` turns writing off. Without a token Sindri only reads, and says nothing about it. Only successful actions are uploaded, blobs before `UpdateActionResult`.

## Alternatives rejected

- A "no execute" switch inside `RemoteExecutor`: its input preparation grafts toolchain trees into the input root, which is wrong for local runs.
- The genuine REAPI `Action` digest as the key: every lookup would have to ingest every toolchain tree into the CAS.
- Lazy ("build without the bytes") fetching on a hit: deferred as a later optimisation.
- The token as a flag: rationale not recorded beyond keeping it out of command lines and logs.
- For the remote-first order in cache mode and the failure threshold: no alternatives were recorded.

## Consequences

- Results are not shared with a remote-execution cluster, which keys on real REAPI action digests, and a server that validates the `Action` blob behind a key would refuse these keys. NativeLink accepts them (the gated live test in `cache_e2e_test.zig`).
- Linux and macOS, or two architectures, never share results, even for actions that do not depend on the host.
- Draupnir refuses requests without a token (0013), so there a tokenless build gets lookup failures, warns once and builds locally. "Read-only without a token" holds only against servers that allow anonymous reads.
- An action whose result references more than 500 distinct blobs is never uploaded (0027's cap; #238). Until #264, `ByteStream` over native gRPC holds whole blobs in memory; the gRPC-web HTTP path streams from and to files.

## Links

- #190: the plan, with decisions 1 to 8; #191, #192, #193, #194: its tasks (PRs #221, #219, #268).
- Decisions [0013](0013-draupnir-wire-contract.md) and [0027](0027-draupnir-fan-out-limits.md): the wire contract.
- #238: chunking batch calls by count; #264: streaming `ByteStream`.
