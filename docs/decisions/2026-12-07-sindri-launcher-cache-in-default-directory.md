# The CI launcher cache stays in the launcher's default directory

- Status: Accepted
- Date: 2026-12-07
- Supersedes: [0237](0237-sindri-branch-checks-in-parallel-with-compile-caches.md) (the launcher cache under `RUNNER_TEMP`)

## Context

[0237](0237-sindri-branch-checks-in-parallel-with-compile-caches.md) kept the `./sindri` launcher's binary in the Actions cache by pointing `SINDRI_LAUNCHER_CACHE` at a directory under `RUNNER_TEMP`. Tests that start `./sindri` themselves (`//:test-rules-consumer`, `//libs/zig/sync-terraform:sync-test`) run it without `SINDRI_*` variables: one strips them, and Sindri's action environment does not pass them. Their launcher looked in `~/.cache/sindri/launcher`, found no binary (`setup-sindri` had fetched the prebuilt one into `RUNNER_TEMP`), and compiled Sindri. That job had not installed the Wasmtime C API: `setup-sindri` skips it after a prebuilt hit when no selected target compiles `apps/sindri`. So `apps/sindri/build.zig` fell back to its macOS default `/opt/homebrew/opt/wasmtime`, and translate-c failed on the missing header. Every branch run that ran those tests failed this way after 0237 merged. It looked like a macOS Zig cache restored on Linux, but every cache key already named the runner OS and architecture.

## Decision

`sindri-compile-cache` restores and saves the launcher binary in the launcher's default directory, `${XDG_CACHE_HOME:-~/.cache}/sindri/launcher`, and does not set `SINDRI_LAUNCHER_CACHE`; it fails if a job already set it. Cache keys stay as in 0237. Changing the path also changes the Actions cache version, so entries saved from `RUNNER_TEMP` are not restored. A test (`.github/actions/sindri-compile-cache/action.test.mjs`) runs the launcher phase and checks the directory, and checks that every key and restore prefix names the OS and architecture.

## Alternatives rejected

- Pass `SINDRI_LAUNCHER_CACHE` through to tests: every test that starts `./sindri`, and Sindri's action environment, would have to know about it; the next such test would break the same way.
- Install the Wasmtime C API in every job: about 10 s a job, and it would hide a test compiling Sindri when a binary was available.
- Make `build.zig` fail with a clear message when no Wasmtime prefix has `wasmtime.h`: a better error, not a fix. It changes Sindri's build, which needs the native and benchmark checks, so it is left out of this urgent fix.

## Consequences

- Tests that start `./sindri` find the binary the job fetched or restored, as they did before 0237.
- The macOS toolchain job ([0231](0231-macos-toolchain-job-on-main-only.md)) still uses its own `RUNNER_TEMP` launcher cache; it installs Wasmtime, so its tests can compile.

## Links

- `.github/actions/sindri-compile-cache/action.yml`, `.github/actions/setup-sindri/action.yml`, `apps/sindri/build.zig` (`resolveWasmtimePrefix`).
- Failing runs 47927906635 and 47929082144; hoddmimir issue for the regression.
