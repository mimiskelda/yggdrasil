# Local action keys name the execution platform of an action without a platform-bound mount

- Status: Accepted
- Date: 2026-12-16
- Supersedes: [0159](0159-sindri-execution-platforms.md) (its "Cache keys" point, for local action keys only)

## Context

A local action key (`src/ir/action_key.zig`) covers argv, environment, input root, outputs, platform properties and the digests of the toolchains and stores an action mounts. A toolchain's digest covers the execution platform's os and arch, and so does a target-defined store's key, so an action that mounts either is keyed per platform. An action with no such mount, such as a `genrule` running the host's `/bin/sh`, `cat` or `uname`, had the same key on every platform. 0159 kept local keys unchanged because "local execution is always on the host", assuming a store serves one host. That does not hold when `SINDRI_CACHE_DIR` is shared between a macOS host and a Linux container, or between machines over a network share: one platform could be served another's result. HM-239 (from review HM-235, finding 6.10, item 4) asked for the fix; the owner delegated the choice and preferred mixing the platform into the key.

## Decision

- **Which actions.** An action is platform-bound when it mounts a `WORKSPACE.kdl` toolchain or a target-defined store (`keysOnPlatform`). Its local key stays its action digest, byte for byte, so none of these actions misses the cache. Every other action, including one whose only mount is `rule_scripts` (a directory whose key is the same on every platform), gets a local key of `sha256("sindri-local-action-v1\0", platform, action digest)` (`localActionKey`).
- **What "platform" means.** The build's execution platform, as 0159 chooses it (`execution_platform.select`): the host for a local build; under `--remote-executor`, the chosen remote platform, or a marker for "none offered" that no real platform matches. The target platform (`--os`/`--arch`) is not in the key: a toolchain-less action runs on the execution platform, and what the target changes reaches the action through its argv and inputs.
- **Only the local action cache changes.** The action digest itself is unchanged, so the remote-cache key (`cacheKey`, built from the action digest and the cache's platform, [0037](0037-sindri-remote-cache-client.md)), the invocation record and the REAPI action digest (encoded separately from the REAPI `Command` and `Action`, with the execution platform's properties, 0159) stay as they were. `ExecuteRequest.local_key` carries the local key, which the scheduler reads and the sandbox executor writes.
- **Remote-cache hits are stored for the platform they were made for.** The caching executor writes a hit under the local key for the platform its remote-cache key names. The command line always sets that to the host, which is the key the scheduler reads; a caching executor configured for another platform (only tests do) writes where no host build reads.

## Alternatives rejected

- **Stamping the store with the host that made it and refusing a foreign one** (HM-239's second option): it would forbid sharing a store between platforms, which is safe for platform-bound actions, the bulk of the cache.
- **Mixing the platform into every action digest:** platform-bound keys would change for no gain, and the remote-cache key, which already names the platform, would change with them, so CI's Draupnir entries would miss once.
- **Mixing the platform into the action digest of toolchain-less actions only:** the same remote-cache miss for those actions, with no benefit, since the remote-cache key already names the platform.
- **Keying `rule_scripts`-only actions as toolchain actions:** their mount's key is the same on every platform, so they would keep the gap.

## Consequences

- Every toolchain-less action misses the local action cache once after upgrading, then is cached as before; platform-bound actions and the remote cache are unaffected, so CI, which starts from an empty local store and reads Draupnir, sees no extra execution.
- A store shared between platforms now serves a toolchain-less action only to the platform that ran it.
- Every local key now names the execution platform, directly or through a toolchain or store digest, which is the keying 0159 asks of #755 before the local action cache serves remote-executed results.
- Not addressed: an action of any kind may run host tools from `/usr` and `/bin` outside its toolchains (under bwrap they are mounted read-only), and their versions are in no key. Two hosts of one platform with different system tools, such as a Debian container and an Ubuntu host, can still share a result; platform-bound actions also run with host tools besides their toolchain. That is a separate hermeticity gap, filed as a follow-up.

## Links

- HM-239, from HM-235 (finding 6.10, item 4).
- `apps/sindri/src/ir/action_key.zig` (`keysOnPlatform`, `localActionKey`), `src/engine/scheduler.zig` (`SchedulerOptions.execution_platform`), `src/engine/pipeline.zig`, `src/remote/caching_executor.zig`.
- [0037](0037-sindri-remote-cache-client.md), [0112](0112-sindri-shared-local-store.md), [0159](0159-sindri-execution-platforms.md).
