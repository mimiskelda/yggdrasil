# 0140. Sindri reuses libcurl easy handles across requests to keep connections open

- Status: Accepted
- Date: 2026-12-03

## Context

Every remote-cache RPC (`remote/grpc.zig`), HTTP blob transfer (`remote/http_blobs.zig`) and package or archive download (`cas/fetch.zig`) created a fresh libcurl easy handle and cleaned it up afterwards. libcurl keeps its connection cache, DNS cache and TLS session cache in the easy handle, so every request opened a new TCP connection and did a full TLS handshake. CI runs every action's lookup against Draupnir over gRPC-web, so each lookup paid the handshake (audit finding 2.12, #679).

Measured on 2026-12-03 from a developer machine:

- Ten small gRPC-web POSTs to `draupnir.mimiskelda.dev` took 5.33 s on fresh connections and 1.64 s on one reused connection (532 ms against 164 ms per request).
- A cold `sindri build //libs/ts/wide-event:test` makes 282 HTTPS requests to the npm registry and the toolchain hosts. Before this change they opened 282 connections. After it they opened 16 (one per concurrent fetch). Summed time in `curl_easy_perform` fell from 186–196 s to 108–127 s over 7 runs. The build's `execute` phase took 19.8–21.0 s before and 14.6–23.1 s after, too noisy on a home connection to give a stable figure.

`cas/fetch.zig` already used libcurl ([0127](0127-sindri-fetch-stall-limits.md)), so the audit's `std.http.Client` part no longer applied. It now shares the same handles.

## Decision

`remote/curl_pool.zig` holds a process-wide pool of up to 64 idle easy handles in lock-free slots. A request takes an idle handle (or creates one) and gives it back when done. `release` calls `curl_easy_reset`, which clears every option but keeps the caches, so the next request to the same host reuses the open connection. One handle serves one request at a time, so concurrent scheduler workers still share no handle state. A release when all 64 slots are full closes the handle.

## Alternatives rejected

- **A `CURLSH` share handle with `CURL_LOCK_DATA_CONNECT`.** It needs lock callbacks, and concurrent blocking `curl_easy_perform` calls from different threads cannot multiplex one HTTP/2 connection anyway: each in-flight request still needs its own connection. The pool gives the same reuse with no locks.
- **A pool per client (`GrpcClient`, `HttpBlobClient`, `Fetcher`).** `Fetcher` is created per package download, so its pool would never be reused without threading a pool through the package stores. One process-wide pool also lets the HTTP blob client reuse the connection the gRPC client opened to the same host.
- **Caching the static `curl_slist` headers per client.** Building the list costs a few allocations per request, not measured; it is dropped because it is small next to a network round trip, and it would tie header lifetime to the client.

## Consequences

- libcurl resends a request whose reused connection turns out to be closed, which needs the body rewound. Unary RPCs (`POSTFIELDS`) and HTTP blob `PUT`s (a seek callback over the file) can be. Streaming RPCs (`ByteStream`, `Execute`) cannot, so they always open a fresh connection (`CURLOPT_FRESH_CONNECT`); they carry large blobs or wait on a remote execution, so a handshake is small next to them.
- A fetch that times out on a reused connection reports no connect times. `Fetcher` counts a transfer that sent its request as connected, so it is still reported as a stall, not a connect timeout.
- Idle handles stay open until the process exits; no cleanup runs at exit.

## Links

- #679, audit finding 2.12
- `apps/sindri/src/remote/curl_pool.zig`
