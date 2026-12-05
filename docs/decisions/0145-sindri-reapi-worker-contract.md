# 0145. A REAPI worker provides a documented set of base host tools; nothing new becomes a toolchain

- Status: Accepted
- Date: 2026-12-03

## Context

The #743 spike ran the repository's actions on a NativeLink worker built on `debian:bookworm-slim`. Locally, Linux actions see the host's `/usr`, `/bin` and `/lib` read-only through bwrap, and macOS actions see the whole host, so every host tool a rule or test calls is there. A worker has only what its image ships, and nothing said what that must be. On the slim image `git`, `xz`, `curl` and the CA certificates were missing: about 90 test failures, and `//libs/zig/curl:zig-cache` failed with `TlsInitializationFailed`, which skipped every `zig_test` and `zig_install`. Rust actions need `/bin/bash` since #745.

Each host tool is either something the worker must ship or something that should become a declared toolchain or input. #753 asked for the contract to be written down and every dependency to be put in one of those two classes.

## Decision

- **The contract is in `apps/sindri/README.md`, "Worker contract".** It covers glibc Linux on the `--remote-platform` os/arch, tools in `/usr/bin` or `/bin` (rules set `PATH=/usr/bin:/bin`), and a list of host tools. It also says what `requires-network` asks of a worker, which platform properties a scheduler must accept, and the toolchain-tree limits.
- **Every host tool found is a required worker tool.** The tools are `/bin/sh`, `/bin/bash`, `/usr/bin/env`, coreutils and the usual text tools, `tar` with `gzip` and `xz`, `git`, `curl`, `ps` (procps) and the CA certificates. Each is a base package of every Linux distribution, and none takes part in what an action produces the way a compiler does:
  - `xz` only packs and unpacks Sindri's own intermediate archives.
  - `git`, `curl` and `ps` are run by tests that exercise programs which call them on a developer's machine.
  - `bash` runs one wrapper script.
  
  A pinned toolchain for any of them would add an input-root graft and a download to every action, to pin tools whose version the outputs do not depend on. So no issue was filed to make one hermetic. `ps` was not on the spike's list: the audit found it, and the live run confirmed it (`//apps/regent:test` failed without procps and passed with it).
- **On `debian:bookworm-slim` the contract is `apt-get install --no-install-recommends git xz-utils curl ca-certificates procps`.** The audit grepped the build rules' preludes and scripts and the test sources of every cached test target. A scratch worker with exactly that image ran the spike's failing targets remotely. The results are in #753's pull request.
- **Lua is not a worker tool.** `libs/ts/protoc-gen-rex-lua`'s Lua spec skips without `luajit` or `lua5.1` on `PATH`, locally as well as remotely, so it never runs as a cached action. Lua is not a base tool, so it should be a declared toolchain (#770). `flock`, which `scripts/validate.test.ts` skips without, is in util-linux and so in every base image.
- **`requires-network` stays the only platform property Sindri sends.** A worker must give such an action DNS, outbound HTTPS and the CA bundle. A scheduler that validates properties must accept it (`supported_platform_properties` in NativeLink).
- **Actions may run as root on a worker.** NativeLink's container runs them that way, so a test that needs a permission error skips under root instead of the contract requiring a non-root user.

## Alternatives rejected

- **Hermetic toolchains for `xz`, `git` and `curl`.** Rejected for the reasons above. For `xz`, the alternative that would remove it is Sindri unpacking the archives itself (it already extracts toolchain archives natively), not a toolchain. That is a performance question, not a contract one, and was not pursued.
- **A worker image in the repository as the contract.** The contract is a list that any image can meet. The dev cluster's image (#754) will carry it, but the README stays the reference.
- **Implementing a contract platform property now.** A property such as `sindri-worker-contract=1` would let a scheduler send actions only to workers that declare the contract.
  - It is cheap to send. The remote executor would add it only to the REAPI `Command` and `Action`. It is not part of the local action key, and the remote-cache key is built from that local key, so neither changes. Only REAPI action digests change, once.
  - It does nothing until schedulers list it. A scheduler that validates properties rejects an unknown name, and the repository's dev cluster config lists only `cpu_count` and `OSFamily` (#754 owns that file).
  - The value needs a rule for when it changes: bump it when the tool list grows.
  
  So it is proposed in #767 instead of being implemented here.

## Consequences

- A new host tool in a rule or test is a contract change. Add it to the README's list, or declare it as a toolchain or input.
- Remotely, Sindri cannot deny the network to actions without `requires-network`, as `--unshare-net` does locally. A worker should, but nothing checks that it does.
- Some failures remain on a contract worker, and none is a missing tool:
  - `//:test-build-rules` cannot find `bun` from a script run in another directory. Toolchain `PATH` entries are exec-root-relative (#750).
  - Tests that expect a permission error that root never gets: one in `//libs/ts/regent:test` (#768) and one in `//apps/sindri:test` (#769).
  - Five `//apps/sindri:test` cases segfault in their in-process HTTP test servers on the linux-aarch64 worker (#769).
- A worker needs no `bwrap`. Without it, Sindri's own sandbox tests fall back with a warning.

## Links

- #753, #743 (spike report), #745, #750, #751, #754, #767, #768, #769, #770.
- [`apps/sindri/README.md`, "Worker contract"](../../apps/sindri/README.md#worker-contract); "Network".
- `libs/roc/build-rules/platform/Action.roc` (`PATH`, `/bin/sh -c`, `Tar`/`Untar`); `Rust.roc` (`sindri-rustc` wrapper, `rust_deps` archives); `Zig.roc` (`requires-network`); `apps/sindri/src/engine/executor.zig` (bwrap binds); `apps/sindri/src/remote/executor.zig` (platform properties).
