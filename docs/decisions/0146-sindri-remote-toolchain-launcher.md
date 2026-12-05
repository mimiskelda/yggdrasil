# 0146. Remote actions see their toolchains by absolute paths, set by an engine launcher

- Status: Accepted
- Date: 2026-12-03

## Context

A remotely executed action gets each requested toolchain as an input directory at `_toolchains/<name>` in its REAPI input root ([0102](0102-fixed-toolchain-mount-path.md), "Elsewhere"). REAPI has no mounts, and the client does not know the worker's exec root, so `RemoteExecutor.prepareRequest` put exec-root-relative values in the `Command`'s environment: `PATH=_toolchains/rust/bin:…` and `SINDRI_TOOLCHAIN_RUST=_toolchains/rust`.

A relative `PATH` entry resolves against the current directory, so a process that changes directory loses the toolchain (#750, found by the #743 spike against NativeLink 1.9.3):

- Cargo runs `RUSTC_WRAPPER=sindri-rustc` from each crate's directory, and its `exec rustc` fails with `rustc: not found`. No Rust action ran remotely: the three `//:cargo-deps-*` actions failed and every `rust_*` action behind them was skipped.
- A Bun test whose subprocess runs a `#!/usr/bin/env bun` script from another directory fails with `/usr/bin/env: 'bun': No such file or directory`.

Locally every case already has absolute paths: `/sindri/toolchains/<name>` under bwrap, `<sandbox>/_toolchains/<name>` otherwise (`engine/executor.zig`, `mountRoot`). Some rules had worked around the remote case themselves: `Action.script` makes each `SINDRI_TOOLCHAIN_<NAME>` a command names absolute (`absolute_toolchain`), and the Zig actions rewrite every relative `PATH` entry against `$PWD`. Nothing did so for `PATH` in Bun or Rust actions, or for a tool a rule runs without a script.

The absolute path has to be made on the worker, from its exec root, at action start. It must not enter the action digest: two clients, or one client in two checkouts, must ask for the same action, and a result must be reusable on a worker with another exec root.

## Decision

- **The engine wraps the command of every remote action that requests a toolchain or package store** (`toolchains.remoteLauncher`, used by `RemoteExecutor.prepareRequest`). Its REAPI `Command.arguments` become `/bin/sh -c <launcher> sindri-toolchains <the action's argv…>`. The launcher, for the mounts in request order:

  ```sh
  export SINDRI_TOOLCHAIN_RUST="$PWD"/'_toolchains/rust'
  export SINDRI_TOOLCHAIN_ZIG="$PWD"/'_toolchains/zig'
  export PATH="$PWD"/'_toolchains/rust/bin':"$PWD"/'_toolchains/zig'${PATH:+:"$PATH"}
  exec "$@"
  ```

  That is what `applyEnv` sets locally, with each mount root at `$PWD/_toolchains/<name>`. The `PATH` line is left out when the mounts add no `path` dir (as `applyEnv` leaves `PATH` alone), and the `${PATH:+…}` suffix only when the action's `env` sets `PATH`, so an action without one gets only the toolchain dirs, as before. The `Command`'s environment is the action's `env` unchanged. `exec` keeps the action's exit status and signals, and a bare `argv[0]` is now looked up on the absolute `PATH` by the shell.
- **The wrapper belongs to the engine, not to the rules' prelude.** Where a toolchain is, and whether that path is relative, is the executor's choice: locally it is absolute already, and only the REAPI executor puts toolchains in the input root. A rule-side prelude (`Action`/`Cmd`, [0126](0126-typed-command-construction.md)) would have to be in every action, including those with no script, and would change every local and remote-cache action key for a problem only remote execution has. The engine wrapper changes nothing outside `--remote-executor`.
- **The action digest stays machine-independent.** The launcher names only `$PWD`, the fixed `_toolchains` directory and the toolchain names; the shell expands `$PWD` on the worker. No client path (the workspace, the store's `.sindri/toolchains/<digest>`) is in the `Command`, and the toolchain contents enter the digest through the input root, as before. The in-process e2e test checks that no blob the client sends contains the workspace or worker path.
- **A cache hit across workers means what a hit across local sandboxes means.** An action's outputs may embed the absolute toolchain or exec-root path of the worker that produced them, as a local output embeds its sandbox's (`.sindri/sandbox/exec-<pid>-<n>`, new per action). Rules that cache such outputs keep them relocatable themselves. The Rust prelude remaps the exec root and the crate store out of rustc's output, and keeps every Cargo-fingerprinted value free of the exec root, finding tools by name on `PATH` ([0144](0144-prebuilt-cargo-dependencies.md)). The absolute `rustc` on `PATH` changes no fingerprint: Cargo keys on `rustc -vV`, not on rustc's path, and the archived units' fingerprints differed only in `path` and the dependency hashes that follow from it (next point).
- **Remote crate actions still miss the `rust_deps` archive, for a reason this decision does not change (#772).** Checked live: the archived units and the ones a remote `rust_test` computes have the same unit hashes, but their fingerprint `path` differs. Cargo hashes the absolute source path of every non-path package, and the prelude's crate store is `pwd -P` of `_toolchains/cargo_crates`. Locally that is the one installed tree on the machine, so the archive hits. Remotely it is an input directory under each action's exec root, so it never does: every remote crate action recompiles its crates.io dependencies, and the `fresh_deps` fixtures fail. The store path came from the exec root before this decision too.
- **Zig's C runtime objects keep rebuilding in each remote action**, since the exec root differs per action (0102, "Elsewhere"). Fixing that would need a worker that offers a fixed toolchain path.
- **Workers need `/bin/sh`, and `/usr/bin/env` for an `env` name that is not a shell name.** Both are in the worker contract ([0145](0145-sindri-reapi-worker-contract.md), #753).

## Alternatives rejected

- **Keep the relative values and fix each rule.** The Zig actions and `Action.script` do it for what they reference, but every tool that changes directory (Cargo's `RUSTC_WRAPPER`, a `#!/usr/bin/env` script, a test's subprocess) would need it, and a rule that runs a tool without a script cannot.
- **A rule prelude in `Action`/`Cmd`.** See above: it would change every local and remote-cache key and still leave actions without a script uncovered.
- **Absolute paths built from the client's view** (for example the client's store path). The path does not exist on the worker, and it would put a machine-specific path in the digest, so no two clients would share a result.
- **A platform property asking the worker to mount toolchains at a fixed path.** REAPI has no such property, and NativeLink and Buildbarn would each need their own configuration. The launcher works on any worker with `/bin/sh`.
- **Remove the rules' own absolutization** (`absolute_toolchain`, the Zig `PATH` rewrite) in this change. With absolute values it does nothing, but removing it changes every local and remote-cache action key that contains it. It is left for a change that changes those keys anyway (#766).

## Consequences

- Remote Rust actions and Bun tests that change directory find their toolchains. Remote crate actions rebuild their dependencies until #772 is fixed. Under `--remote-executor` every action with a toolchain gets a new key once, as its `Command` changed; local and remote-cache (`--remote-cache`) keys are unchanged.
- `SINDRI_TOOLCHAIN_<NAME>` is absolute in every action, local or remote, so a rule may rely on it.
- The `Command` shown by a REAPI server's UI starts with the launcher; the action's own argv follows `sindri-toolchains`.

## Links

- #750 (this fix), #743 (spike report), #753 (worker contract), #766 (removing the rules' workarounds), #772 (the crate store path in Cargo's fingerprints)
- `apps/sindri/src/engine/toolchains.zig` (`remoteLauncher`), `apps/sindri/src/remote/executor.zig` (`prepareRequest`)
- [0102](0102-fixed-toolchain-mount-path.md), [0126](0126-typed-command-construction.md), [0144](0144-prebuilt-cargo-dependencies.md)
