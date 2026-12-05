# 0193. Sindri remote wire details: no `Expect: 100-continue`, a pool above the worker count, libcurl failures on the thread, and HTTP/1.1 test stubs

- Status: Accepted
- Date: 2026-12-04

## Context

The code comments of Sindri's remote wire layer (`apps/sindri/src/remote/` `grpc.zig`, `http_blobs.zig`, `curl_pool.zig` and their tests) recorded several choices that neither `apps/sindri/README.md` nor an earlier record ([0013](0013-draupnir-wire-contract.md), [0037](0037-sindri-remote-cache-client.md), [0140](0140-sindri-curl-handle-pool.md)) states. Decision [0160](0160-no-code-comments.md) removes code comments, so they are written down here.

## Decision

1. **No `Expect: 100-continue`.** Every gRPC and gRPC-web call and every HTTP blob request sends an empty `expect:` header. libcurl otherwise sends `Expect: 100-continue` before a large body and waits for `100 Continue` first, on every large blob `PUT`, and the header breaks some gRPC servers on large POSTs.
2. **The handle pool keeps 64 idle handles** ([0140](0140-sindri-curl-handle-pool.md)), more than the scheduler's worker count, so steady-state requests never close a connection.
3. **A failed `curl_easy_perform` is recorded on the thread.** A Zig error return carries no payload, so `perform` stores the CURLcode and libcurl's error text in a thread-local `last_curl_failure`, and the warning that reports the failed call reads it there.
4. **In-process test servers speak HTTP/1.1.** The standard library has no HTTP/2 server, so `bytestream_test.zig` drives a real `GrpcClient` with native gRPC framing against an HTTP/1.1 stub (chunked bodies, the status in chunked trailers). The client's framing, status handling and libcurl callbacks are the ones it uses over HTTP/2; only the HTTP version differs.
5. **Test stubs work around the standard library's server:**
   - `accept` has no deadline, so a test that fails before making every request it planned opens one connection of its own (or closes the pool's idle handles, which ends the connection the stub reads from) to let the stub return.
   - A stub that reads a request and never answers it discards the rest of the stream rather than looping over `readSliceShort`, which returns 0 at the end of the stream instead of failing and so spins forever once the client hangs up.
   - A streamed response to `HEAD` still writes every declared byte through the body writer, because `end` asserts they all went through even when `HEAD` elides them.
   - A chunked response flushes the body writer before `endChunked`, which writes the last chunk without flushing the body buffer first.

## Alternatives rejected

- Letting libcurl send `Expect: 100-continue`: a round trip before every large body, and some gRPC servers fail on it.
- Returning the libcurl failure through the error: Zig errors carry no payload.
- An HTTP/2 test server: the standard library has none; rationale for not adding one otherwise not recorded.

## Consequences

- `last_curl_failure` describes the last call on the calling thread, so the warning reads it on the thread that made the call.
- The in-process tests do not exercise HTTP/2 itself.

## Links

- #898, the comment removal that moved these here
- `apps/sindri/src/remote/grpc.zig`, `apps/sindri/src/remote/http_blobs.zig`, `apps/sindri/src/remote/curl_pool.zig`
- `apps/sindri/src/remote/bytestream_test.zig`, `apps/sindri/src/remote/http_blobs_test.zig`
