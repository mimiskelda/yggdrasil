# curl

A static libcurl for HTTP(S) clients, built with `zig build` from pinned upstream sources. Sindri's REAPI gRPC client (`apps/sindri/src/remote/grpc.zig`) uses it, so compiling Sindri needs no libcurl, OpenSSL or nghttp2 from the host, and the binary does not link a system libcurl.

| Library | Version | Role |
| --- | --- | --- |
| [curl](https://curl.se) | 8.23.0 | HTTP client (`libcurl`) |
| [nghttp2](https://nghttp2.org) | 1.71.0 | HTTP/2 |
| [Mbed TLS](https://www.trustedfirmware.org/projects/mbed-tls/) | 3.6.8 (LTS) | TLS 1.2 and 1.3 |

`build.zig.zon` pins each release archive by URL and Zig package hash. `build.zig` compiles them into three static libraries for glibc Linux and macOS, writing curl's `curl_config.h` itself instead of running curl's CMake or autoconf probes, and the `curl` module exposes the translated `curl/curl.h` as `c` and links all three:

```zig
const curl = @import("curl").c;

const easy = curl.curl_easy_init() orelse return error.CurlInitFailed;
defer curl.curl_easy_cleanup(easy);
```

The build keeps only what Sindri's client uses:

- **Protocols:** HTTP and HTTPS. FTP, SMTP, WebSockets and the other protocols are compiled out, as are cookies, HSTS, alt-svc, DoH, `.netrc`, MIME and the Kerberos, NTLM and AWS SigV4 authentication methods. HTTP proxies (`https_proxy` and friends) still work.
- **Dependencies:** no zlib, brotli, zstd, libidn2, libpsl or libssh2. gRPC compresses per message, not with HTTP content encoding.
- **Threads:** curl uses its threaded resolver, and Mbed TLS is built with `MBEDTLS_THREADING_PTHREAD`, because Mbed TLS 3.6 keeps its PSA crypto state in globals that concurrent transfers share. The same `MBEDTLS_THREADING_*` macros are passed to curl, because curl's `mbedtls_*` structs contain the mutexes these options add.
- **macOS:** curl links the CoreFoundation and SystemConfiguration frameworks (`lib/macos.c` calls `SCDynamicStoreCopyProxies` once so that `getaddrinfo` works in a forked child, `CURL_MACOS_CALL_COPYPROXIES`). They are linked on the `curl` module, not only on the static library, because a static library's frameworks reach the final link only through a module the executable imports. `build.zig` adds the SDK's framework and library directories itself, because Zig searches them only for a native target and release builds pin `aarch64-macos.15.0`. The frameworks' stubs depend on the SDK's `usr/lib/libobjc`, so that directory is added too.

Mbed TLS has no default trust store, so a client sets `CURLOPT_CAINFO` to the system CA bundle itself (Sindri's lookup is described in [its README](../../../apps/sindri/README.md#tls)).

### Build configuration

- `curl/curl.h` is translated with `CURL_DISABLE_TYPECHECK`: curl's type-checking macros wrap `curl_easy_setopt` in GNU C statement expressions that translate-c cannot express.
- `curl_config.h`'s function and header checks hold for the oldest systems the binaries target: glibc 2.31 and macOS 15.
- curl tests its feature switches with `#ifdef`, so `build.zig` emits no define for a switch that is off; a `#define NAME 0` would still turn it on.
- On Linux, `HAVE_GLIBC_STRERROR_R` is set, because glibc's `strerror_r` returns `char *` under `_GNU_SOURCE`. `HAVE_ARC4RANDOM` is set only on macOS, because `arc4random` needs glibc 2.36, newer than the 2.31 release minimum.

### Prebuilt libraries for tests

`zig build c-libs` installs the three static libraries to `<prefix>/lib`, and `-Dcurl-prebuilt=<prefix>` makes the `curl` module link them from there instead of compiling them (Sindri's `build.zig` forwards its own `-Dcurl-prebuilt`). The cached test actions use it: Zig's cache cannot reuse the C objects across actions, so `//libs/zig/curl:c-libs` (a `zig_install` target) builds them once, for the baseline CPU, and `//libs/zig/curl:test` and `//apps/sindri:test` link its output ([decision 0108](../../../docs/decisions/0108-prebuilt-curl-c-libraries.md)). Release builds and the uncached `-- <args>` re-runs of the tests never set the option.

## Updating

Change the URL in `build.zig.zon`, clear the hash, and let `zig build --fetch` print the new one. On a curl update, compare `lib/Makefile.inc` with `curl_sources` in `build.zig` (and `lib/curl_config-cmake.h.in` with `addCurlConfig` for new feature switches); on an Mbed TLS or nghttp2 update, compare `library/*.c` or `lib/*.c` with their source lists.

## Verification

```sh
./sindri run //libs/zig/curl:test       # the built libcurl has TLS, HTTP/2 and threads, and only HTTP(S)
./sindri run //libs/zig/curl:fmt-check
./sindri run //apps/sindri:test         # Sindri's gRPC client links this library
```
