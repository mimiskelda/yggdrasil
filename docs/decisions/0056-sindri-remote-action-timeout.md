# 0056. Sindri sends the action timeout to REAPI workers in `Action.timeout` (supersedes part of 0030)

- Status: Accepted
- Date: 2026-11-29

## Context

0030 enforces an action's wall-clock limit where Sindri runs it, and keeps the limit out of the action key. Under `--remote-executor` the limit never reached the worker, so a hung remote action ran until the worker's own limit (#282). REAPI carries the limit in `Action.timeout` (field 6, a `google.protobuf.Duration`), and the remote action digest is the digest of the encoded `Action`. A worker therefore cannot be given the limit without changing the remote cache key.

## Decision

- **The resolved limit goes in `Action.timeout`.** It is the same per-target limit that 0030 resolves for local runs. A `none` limit omits the field, so actions without a limit keep their earlier remote digests.
- **The remote action digest covers the limit.** This supersedes 0030's "not part of the action key" decision for the remote action digest only. Changing a target's or a rule's limit re-executes those actions remotely once. Changing the WORKSPACE.kdl default re-executes every remote action once. The local action key still leaves the limit out, so the local action cache is unaffected.
- **A worker's `DEADLINE_EXCEEDED` is a timeout failure.** It is reported like a local timeout, with the label, the limit and the output the worker returned (`timed out after 10m on the remote worker`), and it is never cached. The status is accepted both in `ExecuteResponse.status`, where REAPI puts it, and as the `Operation` error.

## Alternatives rejected

- Enforcing the limit on the client only (cancelling the `Execute` call at the deadline): the digest stays stable, but the worker keeps running the hung process until its own limit.
- Sending the limit for execution while looking up and writing the cache under a timeout-free digest (`UpdateActionResult`): it needs ActionCache write access and two digests per action, and the worker would still record its own result under the real digest.

## Consequences

- A limit change costs one remote re-run of the affected actions.
- A worker that ignores `Action.timeout` still runs to its own limit. If it reports `DEADLINE_EXCEEDED` with no limit sent, the report says it timed out at the worker's own limit.

## Links

- #282 (this change), #229, 0030.
- `apps/sindri/README.md`, "Timeouts"; `apps/sindri/src/remote/executor.zig`; `apps/sindri/src/remote/proto.zig`.
