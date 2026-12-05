# 0011. Sindri builds libcurl, nghttp2 and Mbed TLS from pinned sources

- Status: Accepted
- Date: 2026-11-28

## Context

Sindri's REAPI gRPC client (`apps/sindri/src/remote/grpc.zig`) speaks HTTP/2 through libcurl, over TLS for `https://` endpoints. `apps/sindri/build.zig` translated the host's `curl/curl.h` and linked the host's libcurl dynamically. Every machine that compiled Sindri therefore needed the libcurl development headers (an apt install of about 16 to 23 s in CI), and the release binaries depended on the libcurl of whichever machine ran them (#112).

## Decision

`libs/zig/curl` builds curl 8.23.0, nghttp2 1.71.0 and Mbed TLS 3.6.8 (LTS) from release archives pinned in its `build.zig.zon`. It writes its own `curl_config.h` for an HTTP/HTTPS-only client on glibc Linux and macOS, and Sindri links all three libraries statically. At run time Sindri hands libcurl the system CA bundle: `SSL_CERT_FILE`, or else the first of the usual distribution paths that exists.

## Alternatives rejected

- allyourcodebase/curl (Zig 0.17, curl 8.18): it builds the TLS libraries and zlib as Zig packages but links nghttp2 with `linkSystemLibrary("nghttp2")`. HTTP/2 would still come from the host.
- jiacai2050/zig-curl: it vendors curl, Mbed TLS 3.6.0 and zlib, but not nghttp2.
- There is no Zig package of nghttp2.
- Vendoring only the curl headers: this removes the header install, but the binary would still link the host's libcurl dynamically.
- A Zig HTTP/2 client: no C dependency, but Sindri would need its own HTTP/2 framing, HPACK and flow control, since Zig's standard library has no HTTP/2.
- OpenSSL as the TLS backend: it is several times larger to compile and link than Mbed TLS, which is about 110 C files with an LTS branch. curl no longer has a Secure Transport backend (removed in 8.15), and its Apple SecTrust verification exists only for OpenSSL and GnuTLS. So whichever backend is used, the trust store comes from a CA file.

## Consequences

- Compiling Sindri needs only `zig` and the Wasmtime C API. The first build downloads about 11 MB of archives into Zig's package cache.
- On CI, the cold Linux compile takes 11 to 18 s longer, and the libcurl install is gone.
- The darwin-arm64 binary grows from 13.5 to 15.1 MB.
- On Linux the release binaries link only libc. On macOS they link libSystem, libobjc and the CoreFoundation and SystemConfiguration frameworks.
- macOS trusts the roots in `/etc/ssl/cert.pem`, not the keychain. A root added to the keychain has to be supplied through `SSL_CERT_FILE`.
- Zig 0.17 unpacks the archives into `<package>/zig-pkg/`. Bun's workspace globs therefore match `apps/<name>` depths only, not `apps/**`.
- Updating curl, nghttp2 or Mbed TLS means checking their source lists, and curl's feature switches, against `libs/zig/curl/build.zig`.

## Links

- #112, #173
- `libs/zig/curl/README.md`, `apps/sindri/README.md` (TLS)
