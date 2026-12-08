# Branch checks run a Debug Sindri

- Status: Accepted
- Date: 2026-12-08
- Supersedes: [0237](0237-sindri-branch-checks-in-parallel-with-compile-caches.md) (the rejected "Debug launcher for the checks job", and the Zig caches restored only when no binary was ready)

## Context

A branch that changes Sindri has no prebuilt binary, so the checks job's `./sindri` launcher compiles it, and until now always as the release build (ReleaseFast, static Wasmtime). Measured on `ubuntu-24.04` (4 cores):

| Sindri compile | Debug (`-Dwasmtime-link=dynamic`) | ReleaseFast |
|---|---|---|
| cold | 140 s | 203 s |
| warm caches, one source file edited | 2.6 s | 84 s |
| Zig global cache only | 17 s | 103 s |

A Debug Sindri runs the checks 10 to 25% slower, far less than the compile saves. Debug with static Wasmtime fails to link with Zig's self-hosted linker (0237), so Debug links Wasmtime dynamically. Locally on darwin arm64 the Debug launcher compile took 27 s and the ReleaseFast one 72 s with a warm global cache.

Separately, when the launcher's binary cache hit, `:native` compiled ReleaseFast with cold Zig caches (207 to 286 s) because the Zig caches were restored only when no binary was ready.

## Decision

- **`SINDRI_LAUNCHER_OPTIMIZE`** (`ReleaseFast` default, or `Debug`). In Debug the launcher compiles `-Doptimize=Debug -Dwasmtime-link=${SINDRI_WASMTIME_LINK:-dynamic}` with the release CPU and target flags, into `sindri-compiled-debug` beside `sindri-compiled`; neither mode runs the other's compiled binary. A prebuilt release binary for the hash is used in both modes. The source hash does not change.
- **CI:** `reusable-ci.yaml` takes `launcher-optimize`; `on-pull-request.yaml` passes `Debug` for branches other than `main` and the release-please branch. Main, the release `verify` job and the benchmark stay ReleaseFast. `sindri-compile-cache` keys a Debug binary `sindri-launcher-debug-<os>-<arch>-<hash>` (the ReleaseFast key is unchanged) and saves it when the job compiled it. `setup-sindri` installs the Wasmtime C API when the ready binary is a Debug one (no `sindri-prebuilt` in the entry), since it links Wasmtime dynamically.
- **Smoke tests:** `//apps/sindri:native-debug` is a `zig_compile` with the Debug launcher's flags, and `:smoke-debug-help` and `:smoke-debug-unknown-command` test it. Branch checks drop the release smoke tests (`:smoke-help`, `:smoke-unknown-command`) from their test selection and `compile-for`; main runs both sets. `scripts/sindri-launcher.test.ts` checks the launcher's Debug flags against `:native-debug`, so the smoke tests hit Zig's cache after the launcher compiled.
- **Zig caches:** restored whenever the job compiles `apps/sindri` (`setup-sindri`'s `compile`), and saved only when a build in `apps/sindri` wrote to `apps/sindri/.zig-cache` after the restore (a marker file's mtime) and the exact key missed. The launcher binary is saved only when this job compiled it; a restored binary does not count.
- **Main reports failing checks** in the issue "Repository checks fail on main", as the macOS and Linux arm64 jobs do, since release-only failures now surface on main first.

## Alternatives rejected

- **A cached action for the Debug smoke binary** (`zig_install` of `apps/sindri`): `smoke_test` needs a dep's `ExecutableInfo`, which `zig_install` does not provide, so it would take a `genrule` and a `run_test` around it; the binary would link Wasmtime from the action's toolchain path, which outside the Linux sandbox (macOS) is a removed exec root, so running it needs a library-path override; and the action would compile Sindri again in a fresh Zig cache in every job that changes Sindri, where the `zig_compile` run step hits the launcher's compile. Its only gain, a remote cache hit while Sindri is unchanged, does not arise: `--affected` selects the smoke tests only when Sindri changed.
- **Debug with static Wasmtime, or the LLVM backend in Debug:** static fails to link with the self-hosted linker, and `build.zig` has no LLVM switch; adding one would change the release build and lose most of the Debug compile speed.
- **Serving a compiled ReleaseFast binary in Debug mode (or the reverse):** the benchmark and release checks must measure the release build, so the two never mix.
- **Keeping ReleaseFast for branch checks** (0237): 84 to 203 s of compile on every Sindri-changing push.

## Consequences

- A Sindri-changing push compiles Sindri in seconds to about 2 minutes instead of 1.5 to 3.5 minutes; the checks run a little slower.
- Failures that only the release build shows (static link, ReleaseFast-only behaviour) surface on main, which opens an issue.
- Tests that start `./sindri` themselves without `SINDRI_*` variables (`//:test-rules-consumer`, `//:test-terraform-rules`) run the launcher in ReleaseFast mode, so on a Sindri-changing branch they compile a ReleaseFast Sindri. The plugin sync tests pass `SINDRI_LAUNCHER_OPTIMIZE` through.

## Links

- `sindri`, `apps/sindri/BUILD.kdl`, `.github/actions/sindri-compile-cache/action.yml`, `.github/actions/setup-sindri/action.yml`, `.github/workflows/reusable-ci.yaml`, `.github/workflows/on-pull-request.yaml`, `.github/workflows/on-push-main.yaml`.
