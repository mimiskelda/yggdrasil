# 0107. Sindri shows remote actions by stage, including its own cache check and upload

- Status: Accepted
- Date: 2026-12-01

## Context

[0105](0105-sindri-live-progress-tree.md) planned slice 3 of the progress tree ([#532](https://github.com/mimiskelda/hoddmimir/issues/532)): under `--remote-executor`, show each remote action's REAPI stage (cache check, queued, executing) with its elapsed time and, where the server reports it, the worker; group the actions by stage; split the root counts into queued and executing remotely. Building it settled a few points 0105 left open.

- The gRPC transport already had a streaming call (`Transport.stream`, a `MessageSink` called from libcurl's write callback per message), used for `ByteStream`; `Execute` collected its stream through `callUnary` instead.
- NativeLink 0.7.0 streams `ExecuteOperationMetadata` with `QUEUED`, then `EXECUTING`, then `COMPLETED` on the final `Operation`. It never sends `CACHE_CHECK` (Sindri's own `GetActionResult` comes first anyway) and sends no `partial_execution_metadata`, so no worker; the worker id appears only in the final result's `execution_metadata`, too late to show.
- Before `Execute`, Sindri itself spends time in `ActionCache.GetActionResult` and in uploading missing inputs, which on a cold build can take longer than the remote run.

## Decision

- **Stages** (`events.Stage`): `cache_check`, `uploading`, `queued`, `executing`. The remote executor reports `cache_check` before its `GetActionResult` and `uploading` before `FindMissingBlobs`; the `Execute` stream reports the server's `CACHE_CHECK`, `QUEUED` and `EXECUTING`. `UNKNOWN`, `COMPLETED` and values newer than Sindri are ignored, as is metadata that does not decode: progress is advisory and never fails an action.
- **The event**: `ActionEvent.stage` (index, slot, stage, worker), emitted by the worker thread blocked on the stream under 0105's listener contract. Executors get it through `ExecuteRequest.stages`, an `events.StageReporter` (listener, index, slot) the scheduler sets only when a listener is set; without one the executor pays a null check per stage, and `Execute` reads its stream through the same sink, which decodes each `Operation` once and keeps only the final one.
- **The worker** is `ExecuteOperationMetadata.partial_execution_metadata.worker`, shown as `(<worker>)` after the elapsed time, up to 32 bytes.
- **The tree**: under the phase, one line per stage that has actions, `[n] <stage>`; only the `executing` line has the actions under it, each with its elapsed time in that stage. An action that reports no stage (every local action) keeps its own line under the phase, as in slice 1. A retry clears the action's stage and worker.
- **The root** adds `queued` and `executing remotely` before `cached`, each only when non-zero.
- **Counting**: the tree keeps each slot's stage in a fixed table of 1024 atomics and a count per stage, moved on every `stage`, `retrying` and `finished` event. Slots from 1024 on are not counted by stage.

## Alternatives rejected

- **Only the REAPI stages**: with NativeLink an action would show no stage at all while Sindri checks the cache and uploads its inputs, which is most of a cold remote build's wait.
- **The worker from the final `ActionResult.execution_metadata`**: it arrives as the action finishes, so the line would never show it.
- **One line per action in every stage**: a large remote build has more actions queued than terminal rows; the counts say as much in one line each.
- **Stage counts computed from the drawn slots**: they would stop at 64 slots, and remote builds run with more jobs than that.
- **Reporting stages through a new `Executor` vtable entry**: the request already carries per-action out-parameters (`failure`), and a value on it keeps executors that know no stages unchanged.

## Consequences

- With NativeLink the tree shows cache check, uploading, queued and executing with elapsed times, but no worker names; a server that sends `partial_execution_metadata` gets them without changes.
- The build event stream (#502) can record the same `stage` events per action.
- `docker-compose.reapi.yml` runs NativeLink 0.7.0 on Debian (the image is distroless, so actions had no shell) with a config the worker accepts, so the gated live tests run again.

## Links

- [#532](https://github.com/mimiskelda/hoddmimir/issues/532), [#517](https://github.com/mimiskelda/hoddmimir/issues/517), #502; decision [0105](0105-sindri-live-progress-tree.md).
- `apps/sindri/src/engine/events.zig`, `progress.zig`, `scheduler.zig`; `src/remote/executor.zig`, `proto.zig`, `grpc.zig`.
- [`apps/sindri/README.md`, "Progress"](../../apps/sindri/README.md#progress).
