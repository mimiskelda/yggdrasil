# Zig binaries cross-compile through zig_compile's target

- Status: Accepted
- Date: 2026-12-14

## Context

`zig_compile` is a run step: an uncached `zig build` in the workspace. Its `-Dtarget=` comes through `flags`. `sr.zig.nativeFlags` marks the step `Target` when no `-Dtarget=` is given or when the one given names macOS, because Sindri's own release binary links the CoreFoundation and SystemConfiguration frameworks, and those need the macOS SDK. So `sindri run --os macos --arch aarch64` of a Zig binary fails on Linux with "its run step needs macos-aarch64". This is true even for a pure-Zig program such as hoddmimir's `skuld-cli`. As a result, hoddmimir kept a per-platform native build on Blacksmith and macOS runners for that one package (HM-410, HM-377). Zig ships everything a pure-Zig program needs to link for every target, including macOS's `libSystem` stubs and headers.

## Decision

- **`zig_compile` takes `target`**, a Zig target such as `aarch64-macos.15.0`, usually a `select` on `os` and `arch`. With it, the rule builds in a cached action instead of the run step:
  - The action uses `zig_test`'s prelude: fresh `HOME` and global cache, any `ZigCacheInfo` seed unpacked, and `zig build --fetch`.
  - It then runs `zig build -Doptimize=<optimize> -Dtarget=<target> -Dcpu=baseline --prefix <temporary>` with the links, the `zig_install` prefixes and `flags`, and copies `bin/<binary>` to `output_path`.
  - The run step copies the binary into the workspace.
  - `-Dcpu=baseline` is dropped when `flags` sets `-Dcpu=`, and a `-Dtarget=` in `flags` fails.
- **The action and the run step are `Any`**, macOS included, unless the target or a `-Dcpu=` flag names `native`. The target is part of the command, so each target is its own action key. `zig build` compiles the package's Zig dependencies (path dependencies, generated code) for the target, so nothing is prebuilt per platform.
- **Rules that run the binary stay host-only:**
  - `smoke_test` and `run_binary` are unchanged, and the engine already reports them as "its run step needs `<os>-<arch>`".
  - `zig_test` now refuses `target` with a message that names `zig_compile`.
- **`zig_compile` without `target` is unchanged.** That includes macOS `-Dtarget=` in `flags` staying host-only, which is what a binary that links SDK frameworks needs (`//apps/sindri:native`). The change is additive.
- **`//libs/zig/cross-fixture` is the end-to-end test.** It covers:
  - three pure-Zig targets (`x86_64-linux-musl`, `aarch64-linux-musl`, `aarch64-macos.15.0`);
  - libc builds against glibc 2.31 and macOS `libSystem`;
  - a header check;
  - a `release_asset` that stages each platform from any host.

## Alternatives rejected

- **Drop the macOS exception from `nativeFlags`:** smaller, but it would let `//apps/sindri:native` try a macOS build on Linux and fail on the missing frameworks. The rule cannot tell a framework-linking build from a pure one, so the target has to say so.
- **Keep the run step and only change `exec`:** a cross build would stay uncached, and every release run would rebuild every platform. Issue HM-410 asks for the action to be keyed on the target.
- **A `go_workspace`-style platform list with per-package archives:** Zig compiles a whole program as one unit, and its dependencies are source, not archives, so there is nothing to share between binaries.
- **Shipping or mounting a macOS SDK:** needed only for frameworks and system libraries. It has licensing questions and no consumer yet.

## Consequences

- A consumer moves a cross release onto one Linux x64 host by replacing `flags "-Dtarget=…"` with `target`. A target with a URL dependency also needs a `zig_cache` seed that holds the tarball, because the action has no network. Its `release_asset` must depend on the binary rather than on a smoke test.
- A `zig_compile` with `target` pays a cold Zig cache per action (compiler_rt and std for the target) unless a seed covers it. In exchange it is cached locally and remotely.
- macOS frameworks, SDK-only system libraries and `pkg-config` still need a native build.

## Links

- HM-410, HM-377; [decision 0083](0083-rust-in-sindri.md) (Rust does not cross to macOS); [2026-12-14-go-cross-builds-per-package](2026-12-14-go-cross-builds-per-package.md).
