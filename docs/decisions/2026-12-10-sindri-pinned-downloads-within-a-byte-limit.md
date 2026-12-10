# Sindri pinned downloads stop at a byte limit

- Status: Accepted
- Date: 2026-12-10

## Context

A hash-pinned download (an `http_archive` external or toolchain, a rules or plugin archive pinned by sha256, a plugin store archive pinned by `sha256` or `integrity`) is streamed into `<store>/cas/tmp/` and its hash is compared only once the whole body is on disk. The only bounds on it were the connect timeout and the stall limit of [0127](0127-sindri-fetch-stall-limits.md), which deliberately set no total deadline. A server could keep sending bytes until the disk filled, and only then would the download fail its hash. A `checked` archive already stops at 500 MiB ([`2026-12-09-checked-archives-unpack-within-a-budget`](2026-12-09-checked-archives-unpack-within-a-budget.md)).

## Decision

`cas.fetch.Limits` gains `max_download_bytes`, 16 GiB by default, and every `Fetcher` download into the CAS that has no tighter limit of its own (`fetchHttpArchive`, `fetchPinned`, `fetchSha512`, and `fetchUnpinned`, which `sindri pin` uses) stops as soon as the body would pass it. The partial file is deleted, the download is not tried again, and the error names the limit (`ResponseTooLarge (the response passed its 17179869184-byte limit; 1 attempt)`).

16 GiB is several times the largest archive a toolchain pin is expected to need (compiler and SDK archives run to a few GiB), and still a bounded amount of disk.

## Alternatives rejected

- The expected size next to each pin: none of the lock files Sindri reads (`WORKSPACE.kdl` `http_archive`, `bun.lock`, `Cargo.lock`, `go.sum`) records a size, so it would need a new `WORKSPACE.kdl` attribute and still leave the plugin store archives without one. A fixed ceiling covers every path now; a per-pin size can tighten it later.
- The 500 MiB `checked` limit for every download: toolchain archives pinned by hash are legitimately larger.
- Retrying a download that went over the limit: the same server would send the same oversized body again, up to three times the disk and bandwidth.

## Consequences

An archive larger than 16 GiB cannot be pinned without raising the default. The limit bounds disk per download, not the time it takes; [0127](0127-sindri-fetch-stall-limits.md) still sets no total deadline.

## Links

- `apps/sindri/src/cas/fetch.zig`
- HM-250
