# Sindri gRPC responses stop at a byte limit

- Status: Accepted
- Date: 2026-12-15

## Context

`remote/grpc.zig` appended a whole unary response body to memory with no limit, and its streaming `FrameDecoder` took any 32-bit message length, growing its buffer as the bytes arrived. A misbehaving or hostile remote cache or executor, or an on-path attacker on an `http://` endpoint, could make Sindri allocate until it ran out of memory. Hash-pinned downloads already stop at 16 GiB ([`2026-12-10-sindri-pinned-downloads-within-a-byte-limit`](2026-12-10-sindri-pinned-downloads-within-a-byte-limit.md)).

The largest legitimate responses Sindri asks for:

- `BatchReadBlobs`: at most `batch_request_bytes` of blobs and digests, 4 MiB over `grpc` and 16 MiB over `grpc-web`, plus a status per entry.
- `GetActionResult` and the last `Execute` message: an `ActionResult` of output file entries (about 150 bytes each, so 100 000 outputs is about 15 MB) and any stdout, stderr or file contents the server inlines, which servers keep within their own batch limit (4 MiB in NativeLink, bazel-remote and Buildbarn by default).
- `ByteStream.Read` messages: one chunk each, chosen by the server (16 KiB to a few MiB; 64 KiB in Sindri's test stub), since the default 4 MiB receive limit of grpc-go and grpc-java clients keeps servers below it.
- `FindMissingBlobs`: at most 500 digests. `ByteStream.Write` responses are a few bytes.

## Decision

`GrpcClient` has `max_response_bytes`, 64 MiB by default (`grpc.default_max_response_bytes`), and applies it twice:

- A unary call stops reading once its whole response body would pass the limit.
- A streaming call refuses a frame whose length prefix passes the limit, before it buffers any of its payload, so a stream holds at most one message of that size; the number of messages is not limited, since `ByteStream.Read` streams a blob of any size to a file.

Either fails with `error.ResponseTooLarge`. `grpc.last_oversize` keeps the limit and the endpoint, and the remote cache warning and the remote executor's diagnostic (cache lookup, upload and `Execute`) name them: `ResponseTooLarge: a response from https://cache.example.com passed the 67108864-byte limit`.

64 MiB is four times the largest batch Sindri requests and sixteen times the receive limit servers are built to respect, and it bounds memory per call.

Hash-pinned downloads keep the 16 GiB limit of the earlier record and get nothing more here:

- A per-download limit from the expected size: no pin Sindri reads records a size (the earlier record's rejected alternative still holds).
- A total deadline: [0127](0127-sindri-fetch-stall-limits.md) rejected one, so that large archives on slow links still arrive. A server trickling bytes above 1 KiB/s can hold a build, visibly and interruptibly, but can no longer fill the disk or memory, which is what this record bounds.

## Alternatives rejected

- 4 or 16 MiB, the batch limits: an `ActionResult` with many outputs or inlined streams, or a server with a larger chunk size, may legitimately pass them.
- A limit per method: every response Sindri reads is within the same order of magnitude, and one limit is simpler to state and to test.
- Limiting the total of a streaming call: `ByteStream.Read` and `Execute` streams are bounded by the blob size and the action's duration, not by memory, since each message is handed on and freed.

## Consequences

A blob read in one unary `ByteStream.Read` (the stdout or stderr of a failed remotely executed action that was not inlined or already local) over 64 MiB is shown as `<could not fetch output blob …: ResponseTooLarge>` instead of its contents. Outputs are not affected: they are read in batches or streamed to files.

## Links

- `apps/sindri/src/remote/grpc.zig`
- HM-240
