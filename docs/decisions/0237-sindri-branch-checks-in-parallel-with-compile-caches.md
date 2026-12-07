# 0237. Sindri branch checks: the benchmark beside the checks, and compile caches

- Status: Accepted
- Date: 2026-12-07

## Context

A branch push that changes Sindri took 16 to 21 minutes from push to `Required checks` (runs 47895427015 and 47903407190 on `ubuntu-24.04`), against under a minute for a push that does not (the launcher fetches a prebuilt binary). Almost all of it was compiling Sindri, in series:

- `checks`, step "BUILD.kdl deps in sync": 236 to 291 s. `sync --check` itself took about 1 s (`execute_ms=924`); the rest was the `./sindri` launcher compiling Sindri (ReleaseFast, static Wasmtime, `-Dcpu=baseline`), because no prebuilt binary exists for a branch's source hash.
- `checks`, step "Affected checks": 282 to 404 s, of which `//apps/sindri:test` was 221 s in one run (Zig's summary: translate-c 45 s, compiling the test binary 6 s, running about 650 tests 1 to 2 min; the rest is Zig's own start-up in a fresh global cache, below).
- `sindri-bench` started only after `checks` (`needs: [plan, checks]`) to reuse the binary `checks` uploaded (`sindri-head`). Its "Benchmark base and head" step took 335 to 380 s, all of it measuring: four rounds of about 84 s each. The base binary was the base's prebuilt release, so the job compiled nothing.
- `setup-sindri`: 18 to 60 s, of which mise resolving and installing `rust@1.100.0` through rustup took 10 to 46 s in every job, though nothing in CI uses it (Sindri's Rust rules use `WORKSPACE.kdl`'s `rust` toolchain, and rustup's toolchains live outside the mise cache).

The launcher's compile, measured on `ubuntu-24.04` with a temporary workflow (2026-12-07, run 47910386848):

| | ReleaseFast | Debug |
|---|---|---|
| `zig build` compiling its build runner, empty global cache | 73 s | 82 s |
| the build after that, empty caches (translate-c tool 40 to 44 s, C libraries 10 s, Sindri) | 124 s | 50 s |
| warm global and local Zig cache, after editing a Sindri source | 79 s | 2 s |
| warm global cache only | 96 s | 16 s |

`zig build test` in `apps/sindri` took 206 s from empty caches and 73 s warm after a source edit. Debug with static Wasmtime fails to link with Zig's self-hosted linker (`undefined symbol: wasm_engine_new`); Debug needs `-Dwasmtime-link=dynamic`.

The remote cache does not help the launcher: it runs `zig build` directly, outside Sindri, to produce the binary Sindri needs to talk to the cache.

## Decision

- **The benchmark runs beside the checks.** `sindri-bench` needs only `plan`. Its launcher compiles the head with the same command as before (ReleaseFast, static Wasmtime, baseline CPU, glibc 2.31 floor), and the base is still its prebuilt release. `upload-sindri` and the `sindri-head` artifact are gone. `Required checks` is unchanged: it passes only when `plan` and `checks` passed and the benchmark passed or was not needed. At most three Linux jobs run at once per push (`plan`, `checks`, `sindri-bench`).
- **Compile caches** (`.github/actions/sindri-compile-cache`, used by `checks` and `sindri-bench`):
  - The launcher's binary per source hash (`SINDRI_LAUNCHER_CACHE` under `RUNNER_TEMP`, key `sindri-launcher-<os>-<arch>-<hash>`), as the macOS job does ([0231](0231-macos-toolchain-job-on-main-only.md)). A re-run, or a rebase that leaves Sindri's sources alone, finds the binary and compiles nothing. The binary targets a baseline CPU, so it is valid on every runner.
  - Zig's global cache and `apps/sindri/.zig-cache`, restored only when no binary was ready, keyed by the runner's CPU model and the files that decide what they hold (`mise.toml`, `wasmtime.version`, the `build.zig` and `build.zig.zon` of `apps/sindri`, `libs/zig/curl` and `libs/zig/kdl`), with the CPU model's prefix as the fallback. Zig builds its build runner and the translate-c tool for the native CPU, so an entry saved on one CPU model misses on another: with the key per source only, two runs restored the entry and still compiled for 197 to 267 s (runs 47915170944 and 47917591097, Intel Xeon 6975P-C against AMD EPYC 9V45). With the CPU in the key, a job on a model that has an entry compiles in about 100 s instead of about 200 s (run 47919626479).
  - Each is saved by the job that compiled, on any branch, only when it did not restore that exact key; a concurrent save of the same key fails without failing the job. Branch entries serve that branch's later pushes; entries saved on `main` serve every branch. `main` saves one whenever its checks compile Sindri, which is after every Sindri change, before the release pipeline publishes the prebuilt binary.
- **No rust in `setup-sindri`.** It installs only zig, roc, buf and Bun from `mise.toml`.

Push to `Required checks` for a push that changes Sindri, after this change (same kind of change: an edit to `apps/sindri/src/root.zig`; the benchmark ran without a pull request, so without the reuse job):

| | before | after, no Zig cache entry for the runner's CPU | after, entry for the CPU |
|---|---|---|---|
| push to `Required checks` | 15 min 52 s, 20 min 39 s | 9 min 6 s, 9 min 11 s, 11 min 37 s | 7 min 6 s |

The 11 min 37 s run had a slow benchmark runner (386 s measuring against 209 to 292 s in the others). A later run (47922466043) put the checks job on a third CPU model (Xeon Platinum 8370C) with no entry: its compile took 255 s and the run 10 min 30 s, while the benchmark job restored its CPU's entry through the prefix fallback after the dependency files had changed and compiled in 100 s. The first pushes after a CPU model or a dependency change pay the cold compile; `main` fills each model's entry as its checks compile. A push that left the Sindri sources as they were (run 47924604342) restored the launcher's binary in both jobs and compiled nothing: the benchmark job took 3 min 52 s; the run took 9 min 13 s because the checks job's `./sindri test` spent 265 s after its build phase running the uncached tests (35 to 79 s in the other runs).

The floor with these jobs is about 7 minutes: the benchmark job's set-up (about 20 s), its compile (about 100 s warm) and its measurement (214 to 386 s), beside the checks job's compile and its `//apps/sindri:test` action (about 220 s). Going lower needs a shorter benchmark (fewer rounds, which changes the gate) or a faster `//apps/sindri:test` action.

The benchmarked binary is the same build as before. Two jobs compiling one head with this command produced binaries that differ only in `.debug_line` (267 bytes of 46.8 MB, a path); a head whose only change was an unused declaration compiled byte-identical to the base's prebuilt release.

## Alternatives rejected

- **One early job that compiles the head and hands it to the checks and the benchmark:** both then wait for the compile, so the critical path is compile plus the longer of the two, about the same as each job compiling for itself in parallel, with one more job and an artifact round trip.
- **A Debug launcher for the checks job:** its compile is 2 to 16 s warm against about 100 s, but the checks job is not shorter than the benchmark job, so wall time barely moves. It also needs dynamic Wasmtime (static fails to link in Debug), a launcher switch, and a binary kind that must never reach the launcher cache that the benchmark or the `sindri-prebuilt` releases read.
- **A Zig cache keyed only by the sources:** restored on every runner and saved nothing on most of them (see Decision).
- **Fetching the launcher's build from the remote cache:** the launcher builds Sindri with `zig build`, not as a Sindri action, so there is no action key to look up without a Sindri binary; and a changed Sindri source misses anyway.
- **Splitting the benchmark's rounds over several runners:** paired rounds on one runner are what keeps the gate's noise at about 1% ([0138](0138-sindri-bench-paired-runs.md), [0218](0218-ci-on-github-hosted-runners.md)).
- **Saving the caches on `main` only, as the sync resolver cache does:** a branch's second push on the same CPU model would compile from scratch again; the entries are about 80 MB and saved only on a miss.

## Consequences

- A Sindri-changing push reaches `Required checks` in 7 to 9 minutes instead of 16 to 21.
- The checks job is now usually the longer of the two; most of it is `//apps/sindri:test`, whose action starts Zig with a fresh global cache and pays the build runner and the translate-c tool (about 2 minutes) every time. Hoddmimir issue 1068 tracks seeding that action's cache.
- The Actions cache holds a few more entries per Sindri branch (the binary, about 47 MB, and a Zig cache entry for each new CPU model, about 80 MB), evicted least recently used first.

## Links

- Hoddmimir issue 1066 (tracking), hoddmimir issue 1064 (the macOS job's compile)
- `.github/actions/sindri-compile-cache/action.yml`, `.github/workflows/on-pull-request.yaml`, `.github/workflows/reusable-ci.yaml`, `.github/workflows/reusable-sindri-bench.yaml`
