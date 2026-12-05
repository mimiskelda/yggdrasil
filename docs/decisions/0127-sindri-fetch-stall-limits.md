# 0127. Sindri fetches: libcurl with the remote cache's stall limits, no total deadline

- Status: Accepted
- Date: 2026-12-02

## Context

`cas.fetch.Fetcher` downloaded toolchain archives, Bun tarballs and crates with `std.http.Client`, which has no connect or read timeout. A TLS connection that stopped sending mid-body blocked in `recvmsg` for 66 minutes at 0% CPU while Sindri held the store's toolchain lock and `scripts/validate.ts`'s machine-wide lock (#606). The bounded retry of #559 never ran, because a stall never fails. The remote cache's HTTP blob client already gives up on libcurl's terms: 10 s to connect (TLS included) and a transfer slower than 1 KiB/s for 30 s, with no total deadline so large blobs survive slow links.

## Decision

`Fetcher.download` uses libcurl (the static build of decision 0011) with the same policy, defined once as `fetch.Limits` and used by `remote/http_blobs.zig` as its defaults: `CURLOPT_CONNECTTIMEOUT_MS` 10 000 and `CURLOPT_LOW_SPEED_LIMIT`/`TIME` 1024 B/s for 30 s. A timeout is `error.FetchStalled`, retried like any failed download (3 attempts in all). `Fetcher.last_failure` keeps whether the connect/TLS handshake or the transfer stalled and the bytes received, so the final error names the URL, the bytes and the stall. There is no total per-archive deadline: an archive that keeps arriving at 1 KiB/s or more is never cut off, and one that stops fails within about 30 s per attempt.

## Alternatives rejected

- `SO_RCVTIMEO` on `std.http.Client`'s socket: the client owns the connection and does not expose it before the TLS handshake, `std.Io.Threaded` would have to map the resulting `EAGAIN` to a stall, and the behaviour differs between Linux and macOS. It would also be a second policy next to the remote cache's.
- A watchdog that cancels the `std.Io` task after an idle period: depends on cancellation interrupting a blocked `recvmsg` on every platform, and needs its own progress counter.
- A short total deadline per archive: fails large archives on slow links, which an idle or low-speed limit lets through (#606).

## Consequences

- Fetches verify TLS with Mbed TLS against the system CA bundle (`SSL_CERT_FILE`, else the distribution paths; see the Sindri README, "TLS"), as the remote cache does, instead of `std.crypto`'s bundle. On macOS a root added only to the keychain now needs `SSL_CERT_FILE`.
- libcurl honours `https_proxy`, `http_proxy` and `no_proxy` for fetches.
- Fetches use HTTP/2 over TLS where the server offers it, and follow up to 10 redirects.

## Links

- #606, #559; `apps/sindri/src/cas/fetch.zig`; decision 0011.
