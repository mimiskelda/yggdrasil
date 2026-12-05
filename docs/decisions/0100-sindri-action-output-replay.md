# 0100. Sindri prints successful actions' output and replays it on a cache hit

- Status: Accepted
- Date: 2026-12-01

## Context

This supersedes point 4 of [0037](0037-sindri-remote-cache-client.md) where it says stdout and stderr are neither fetched nor uploaded.

Sindri captured every action's stdout and stderr and stored their digests in the local action cache, but printed them only when an action failed. A successful action's compiler warnings and tool output were never shown, executed or cached, and a remote cache entry did not carry the streams at all: uploads left the digests out and a remote hit recorded empty placeholders. The Bun and Rust rules worked around this by logging to `<package>/<name>.log` and printing the log from their run step.

## Decision

- **Print on every successful action, executed or cached.** After an action succeeds, the scheduler writes its non-empty stdout and then stderr to stderr as one block headed `From //pkg:target#<n>:`, with ` (cached)` for a hit. Showing the output only on a hit would print nothing on the first build and warnings from the second on, so both paths print.
- **On by default; `--no-action-output` turns it off** (`build` and `run`). This matches Bazel, which replays cached action output, and the output is what a developer needs to see.
- **One block per action, written under the scheduler's lock.** The streams are read from `LocalCas` outside the lock and written with one flush inside it, so parallel actions never interleave within a block.
- **Empty streams are never read.** A digest with `size_bytes == 0` skips the CAS read, so a warm build of quiet actions does no extra I/O.
- **Executors put the streams in `LocalCas`.** Every successful `ActionResult` an executor returns carries the true stream digests, and each non-empty stream's blob is in `LocalCas`; a stream that cannot be obtained gets the empty digest and prints nothing. The local sandbox already stored them. The remote cache uploads them with the outputs and fetches them in the same batch on a hit, where a missing stream blob is a miss like a missing output (re-running uploads it again); a stream over the upload limit is left out of the uploaded result. Remote execution stores inline bytes or downloads the blob, and a stream it cannot fetch becomes empty rather than failing the action. A remote entry without streams is still a hit. Draupnir needed no change: it already verifies stream blobs and counts them toward its 500-blob limit.
- **stderr, not stdout.** Sindri's stdout carries `built ...` lines and machine-readable output (`--output=json`), which replayed tool output must not corrupt.
- **Rules that log to a file keep doing so.** Their actions redirect both streams to the log, so the replay prints nothing for them and `sindri run` prints the log once.

## Alternatives rejected

- Replay only on a cache hit, as the request first described: the first build would stay silent while later ones print, the reverse of what a user expects.
- Off by default, with a flag to turn it on: warnings would stay hidden unless someone knew to ask for them, which is the problem being fixed.
- Stream an executed action's output live while it runs: parallel actions would interleave line by line, and a cached action has no live output to stream; the block form treats both the same.
- Let the scheduler fetch remote stream blobs itself: it would need a second path to the remote CAS. Making each executor deliver the streams into `LocalCas` keeps the scheduler on one path.

## Consequences

- Actions that write to stdout or stderr on success now show up in every build; a noisy rule can redirect to a log as the Bun and Rust rules do.
- Remote cache entries are larger by the stream blobs, which count toward Draupnir's 500-blob limit per result.
- An action with 499 outputs and non-empty stdout and stderr exceeds the 500-blob limit and is no longer uploaded.

## Links

- Issue #500.
- `apps/sindri/src/engine/scheduler.zig` (`writeActionOutput`), `apps/sindri/src/remote/caching_executor.zig`, `apps/sindri/src/remote/executor.zig`.
- `apps/sindri/README.md`, "Action output".
