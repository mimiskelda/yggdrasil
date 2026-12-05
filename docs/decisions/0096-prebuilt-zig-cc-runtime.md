# 0096. Rust actions unpack a prebuilt `zig cc` runtime from a cached action per Cargo target

- Status: Accepted
- Date: 2026-12-01

## Context

Every Rust action points Zig's caches at a fresh directory in the exec root ([0083](0083-rust-in-sindri.md), decision 6), and `zig cc` links its build scripts, proc macros and programs (decision 7). So each action built `zig cc`'s runtime from scratch: compiler_rt and ubsan_rt, and for Linux targets also the glibc stubs, crt files and libunwind. hoddmimir decision 0092 (Measurements) put it at about 5 s of a 9 s action (#484). The fix had to stay hermetic and remotely cacheable: no host state, and no cache directory outside the action's declared inputs.

How Zig keys these artefacts decides what can be shared. Measured with Zig 0.17.1 on darwin arm64, by building a cache and then reusing it from another directory:

- The manifests store input paths relative to the Zig lib dir and the cache dir, so a cache can move. compiler_rt and ubsan_rt (Zig compilations) hit from any exec root and with any Zig install path.
- The C compilations (the glibc stubs and crt files, libunwind) hash the absolute paths of the `zig` executable and its lib dir. With the same install they hit from any exec root and cache directory. From another install path they are rebuilt: 0.6–0.9 s for `x86_64-linux-gnu.2.31`, against 6.0–6.6 s for a cold cache.
- The runtime is keyed by link flags: on Linux, Cargo's link shapes need two compiler_rt variants.
- A cache without its `z/` (per-file ZIR, 43 MB) and `tmp/` directories still hits. That leaves 6.5 MB for darwin and 18 MB for each Linux target.

## Decision

- **A cached action per Cargo target.** The rule `zig_cc_runtime` (root target `//:zig-cc-runtime`) has one action for each `Rust.cargo_targets` entry. Its inputs are only the `rust` and `zig` toolchains. It sets up the same `zig cc` wrapper as the Cargo prelude, and rustc links an empty program through it with the flag shapes Cargo uses: opt-level 0 with and without debug info, and opt-level 3 with `strip=debuginfo`. For the host it also links a proc macro. The action then archives the Zig cache, without `z/` and `tmp/`, as `zig-cc-runtime/<triple>.tar`, with sorted entries, fixed times and owner 0. A target whose std the `rust` toolchain lacks (for example `x86_64-apple-darwin` on an arm64 Mac) gets an empty archive.
- **Rust actions unpack it.** `rust_binary`, `rust_static_library`, `rust_test` and `rust_clippy` take the directory from the dep's `ZigCcRuntimeInfo` provider, and analysis fails without one. The prelude extracts the host's and the target's archives into the action's writable Zig cache before Cargo runs. `cargo_lockfile` links nothing and does not take it.
- **`./sindri sync` adds the dep.** The `rust` resolver gives every Rust target `//:zig-cc-runtime` next to `//:cargo-workspace`, but not the lockfile check.
- **rustc builds the runtime,** not hand-written `zig cc` calls. The runtime then follows whatever flags the pinned rustc passes, rather than a copy of them.

Measured on darwin arm64 (Apple silicon, other workers loading the machine, load average about 7). Each pair below is the same action with the unpacking on and off, and each action was forced to run again:

| Action | Before (builds the runtime) | After (unpacks it) |
| --- | --- | --- |
| `//libs/rust/binary-fixture:test` (host) | 13.3 s | 4.7 s |
| `//libs/rust/cross-fixture:cross-fixture` (host, release, `cc` crate) | 7.0 s | 1.9 s |
| `//libs/rust/cross-fixture:cross-fixture-linux-x64` (cross) | 9.3 s | 2.0 s |
| `//libs/rust/cross-fixture:cross-fixture-linux-arm64` (cross) | 11.7 s | 2.1 s |

Every run was repeated, and at load averages up to 25 the ratio was the same: after was 4.7–8.5 s for binary-fixture's tests, against 10.3–24.1 s before. A probe in the prelude (since removed) listed the runtime libraries the action had written to the Zig cache:

- Before: `libcompiler_rt.a` and `libubsan_rt.a` on darwin, and for each Linux target two of each plus `libunwind.a`, `libc_nonshared.a` and the glibc stubs (`libc.so.6`, `libm.so.6`, …).
- After: none, in all four actions.

The runtime actions take 15 s (darwin) and 20–30 s (each Linux target) once per toolchain pin, and the remote cache shares them.

## Alternatives rejected

- **A shared read-only Zig cache directory on the host,** or one mounted into every action: it is host state outside the action's inputs, it is not remotely cacheable, and Zig writes lock and manifest files into its cache.
- **A toolchain-like tree that Sindri builds and mounts:** no toolchain kind is built by an action, and action outputs are files, not trees. It would need a new Sindri feature for the same result as an archive input.
- **One action for every target:** it runs one after another about a minute of work that four actions run in parallel. Its single archive would also make every Rust action unpack runtimes it does not link.
- **Linking with `zig cc` directly, copying rustc's flags:** the flags change with rustc, and a mismatch is silent, since Zig just builds the runtime again in every action.
- **A fixed absolute path for the Zig install,** to make the C objects hit on any machine: the obvious place, `/tmp` or another directory outside the sandbox, is shared host state on macOS, and copying the 200 MB `zig` binary into each action costs more than it saves.

## Consequences

- A changed Rust action no longer builds compiler_rt or ubsan_rt anywhere. In the same checkout on macOS, it builds no runtime at all for any target: the toolchain resolves to the same `.sindri/toolchains/<digest>` path that built the archive.
- **The C runtime still builds where the Zig path differs.** Under bubblewrap on Linux the toolchain is mounted inside each exec root, and remote execution and other checkouts give other paths. There the glibc stubs, crt files and libunwind are rebuilt, about 0.6–0.9 s per Linux target (measured on darwin by moving the Zig install). compiler_rt still hits. A fixed toolchain mount path in the Linux sandbox would remove this (#495).
- **Archive bytes are not reproducible across machines.** Zig's manifests record the inode and mtime of their inputs, and the C objects embed absolute paths. A Rust action's key includes the archive's digest, so two machines get the same Rust action keys only when they share the runtime action's output through the remote cache, as for any other generated input. Two machines that build the runtime themselves get different keys for their Rust actions. Their results are equally correct, but neither reuses the other's.
- A new flag shape from Cargo or rustc (a new profile setting, a pin bump) can make Zig miss the archive and silently rebuild the runtime in every action. Checking that takes the probe above.
- A Zig or Rust pin bump rebuilds the runtime once, since both toolchains are in its action key.

## Links

- #484, and #435 / hoddmimir decision 0092 (Measurements), where the cost was found.
- [0083](0083-rust-in-sindri.md) (decisions 6 and 7), [0093](0093-rust-musl-deferred.md).
- `libs/roc/build-rules/zig_cc_runtime.roc`, `libs/roc/build-rules/platform/Rust.roc`, `libs/zig/sync-rust/src/resolve.zig`.
