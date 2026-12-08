# Sindri's remote executor converts each input directory to REAPI once per build

- Status: Accepted
- Date: 2026-12-07

## Context

With `--remote-executor`, `RemoteExecutor.prepareReapiAction` converts the action's whole local input Merkle tree into REAPI `Directory` blobs: it reads each directory node from the local CAS, decodes it, encodes the REAPI message and hashes it. It runs on every `checkCache` and again in `execute` on a miss, and nothing is kept between actions, so a tree every action shares, such as a toolchain grafted under `_toolchains/`, is converted again for each one (hoddmimir issue 732, a follow-up of hoddmimir issue 679). It builds on [2026-12-07-sindri-scheduler-lock-scope](2026-12-07-sindri-scheduler-lock-scope.md), which moved Merkle building out of the scheduler lock, and [2026-12-07-sindri-no-repeated-hashing](2026-12-07-sindri-no-repeated-hashing.md), which kept the HashMap Merkle builder.

Measured before the change (ReleaseFast, darwin-arm64) on a generated tree shaped like the Zig toolchain (1,187 directories, 17,737 files): one `prepareReapiAction` took 20.7 to 23.6 ms, median 21.7 ms, which confirms the issue's 20 ms.

## Decision

- `RemoteExecutor` keeps a directory memo: local directory digest to its REAPI `Directory` digest, encoded bytes, file digests and child directory digests. Conversion walks the tree; a directory found in the memo contributes its stored blob and file digests and its children are walked the same way, without reading or decoding the local CAS, encoding or hashing. A directory not found is converted as before and stored.
- A directory digest already visited in the same action is skipped: its blobs and files are already in the action's lists, so the lists come out as before.
- The memo is shared by concurrent actions under one `Io.Mutex`, taken per lookup and per insert; entries are immutable and live in an arena, so a pointer read under the lock stays valid after it is released. Two actions that convert the same directory at once both encode it; the second insert keeps the first entry.
- It lives as long as the `RemoteExecutor`, which is one build, and is bounded at 128 MiB (`RemoteExecutorConfig.directory_memo_bytes`) counting the stored bytes and digests. Past the bound nothing more is stored and new directories are converted every time, as before. The Zig-toolchain-sized tree takes about 2.6 MB.
- Blobs taken from the memo are borrowed by the prepared action, which frees only the bytes it owns (`PreparedReapiAction.owned_bytes`); `InMemoryBlob.bytes` is now const.

REAPI digests, blobs, their order and the file digest list are unchanged: a test pins the input root digest and a hash over the prepared action's blobs and files to the values the code produced before the change, with the memo off, cold, warm and past its bound, and another checks that concurrent actions produce what they produce without the memo.

Measured after (same tree and build): first conversion 23.2 to 23.7 ms (within noise of before), every later one 0.76 to 1.1 ms, median 0.8 ms, a 27-fold drop per action for every remote cache check and execution that shares the tree.

## Alternatives rejected

- **Handing the prepared action from `checkCache` to `execute`**: needs a map spanning the two calls and saves only the second conversion of a miss; the memo removes that one and every other action's as well.
- **Memoizing whole flattened subtrees** (every blob and file of a subtree in one entry): skips the per-directory walk, but stores each directory once for every ancestor, so memory grows with depth times size.
- **An unbounded memo**: a build with many distinct input trees would keep every directory it ever converted.
- **Evicting entries when the bound is reached**: prepared actions borrow entry bytes, so eviction would need reference counts; stopping inserts keeps conversion correct and the bound well above a build's shared trees.
- **No measurement on a real `--remote-executor` run**: no remote executor is available; the measured cost is the local conversion the memo removes, which does not depend on the server.

## Consequences

A build with `--remote-executor` holds up to 128 MiB more memory. Local executions and `--remote-cache` are unaffected.

## Links

- hoddmimir issues 732 and 679.
- `apps/sindri/src/remote/executor.zig`, `apps/sindri/src/remote/cache_client.zig`.
