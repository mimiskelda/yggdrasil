# Sindri's progress tree keeps its sequentially consistent atomics and layout

- Status: Accepted
- Date: 2026-12-07

## Context

Hoddmimir issue 673 (audit item 2.4) proposed three changes to `apps/sindri/src/engine/progress.zig`: switch the per-slot seqlock to `.acquire`/`.release` with `.monotonic` payload operations instead of `.seq_cst` everywhere, skip idle slots in `Tree.snapshot`, and pad the hot per-slot state (`Slot`, `slot_stages`) to cache lines against false sharing. The issue asks for each finding to be confirmed by measurement first, and for no change that adds complexity without a measurable gain.

The facts on `main`: `Tree.snapshot` reads `max_slots` = 64 slots, 28 `.seq_cst` loads each (1,792 loads), once per 100 ms tick. A local action emits two events (`started` and `finished`, plus `retrying` per retry); remote execution adds a few `stage` events. Each event is up to about two dozen atomic writes. The tree is created only when stderr is a terminal and neither `--no-progress`, `--ci` nor `SINDRI_NO_PROGRESS` is set, so the benchmark gate, CI and piped runs never run this code.

## Decision

All three findings are dropped and the code is unchanged. Measured on an Apple M3 (arm64), ReleaseFast, with a throwaway harness that drives `Tree.listener()` and `Tree.snapshot()` directly, comparing `main` with a prototype of all three proposals (release/acquire seqlock, idle slots returned after one seq/busy/seq check, `Slot` aligned to `std.atomic.cache_line`), and with a second prototype that also pads each `slot_stages` entry to a cache line. The machine was shared with other builds, so the ranges are the spread over repeated runs:

| Path | `main` | Prototype | Prototype with padded `slot_stages` |
| --- | --- | --- | --- |
| `started` + `stage` + `finished`, one thread | 36.3–93.7 ns per action | 37.8–40.9 ns per action | 37.3–42.5 ns per action |
| `snapshot`, all 64 slots idle | 885–1,315 ns | 757–771 ns | 882–941 ns |
| `snapshot`, all 64 slots busy | 864–964 ns | 736–747 ns | 928–940 ns |
| `stage` events, 4 threads on adjacent slots | 226–289 ns per event | 247–360 ns per event | 191–211 ns per event |
| `stage` events, 8 threads on adjacent slots | 512–1,090 ns per event | 541–559 ns per event | 572–600 ns per event |

- **Seqlock orderings:** no gain on the writer path. On arm64 a `.release` store and a `.seq_cst` store are both `stlr`, and an `.acquire` and a `.seq_cst` load both `ldar`. At about 40 ns per action, the whole event path is under 0.1% of a cached action, which costs tens of microseconds or more.
- **Skipping idle slots:** the prototype's snapshot is about 130 ns faster per 100 ms tick, about 1.3 µs per second, and as much with busy slots as with idle ones, so skipping idle slots is not where the time goes. Copying the 64-slot `Snapshot` costs more than the loads.
- **Padding `Slot` and `slot_stages`:** even in a synthetic loop of back-to-back `stage` events from four or eight threads, the padded prototypes fall inside `main`'s own spread (512–1,090 ns per event with eight threads). In a build, `started` and `finished` are emitted under the scheduler's mutex. `retrying` (once per retry) and the remote executor's `stage` events (a few per action, spread over its run time) come from worker threads without it, far too rarely for cache-line transfers to add up. `moveStage` also updates the shared `stages` counters on every stage transition. That is true sharing, and padding cannot remove it.

End to end, a warm `./sindri build //...` in this repository (45 cached actions) run through `script` for a pseudo-terminal took 579 ± 97 ms with the tree and 637 ± 69 ms with `SINDRI_NO_PROGRESS=1` (hyperfine, 30 runs each). The whole tree's cost is below the run-to-run noise, and the atomics are a small part of that cost.

## Alternatives rejected

- **Landing the release/acquire seqlock anyway, for x86-64, where a `.seq_cst` store is an `xchg`:** that saves at most a few hundred cycles per action, on terminal runs only. It also trades orderings that are obviously correct for a hand-ordered seqlock: Zig has no `fence`, so every payload access would have to be `.release` or `.acquire` to stay correct, and the gain cannot be measured here.
- **Padding `Slot` and `slot_stages` to cache lines:** it grows the 64 slots from 12 KiB to 16 KiB (`Slot` is 192 bytes and the arm64 and x86-64 cache line in `std.atomic` is 128) and `slot_stages` from 1 KiB to 128 KiB, and no real workload has the contention that would make up for it.
- **Committing the microbenchmark:** it measures code that the issue leaves unchanged, and it would be a harness to maintain for no gate.

## Consequences

- `progress.zig` and Sindri's behaviour are unchanged; nothing goes through the performance gate.
- Revisit this decision if a profile of an interactive run shows the progress tree's atomics, for example if `max_slots` grows by an order of magnitude or stage events become per-byte or per-chunk.

## Links

- Hoddmimir issue 673; `apps/sindri/src/engine/progress.zig` (`Slot`, `Tree.snapshot`, `Tree.moveStage`); `apps/sindri/src/cli/main.zig` (when the tree is created).
