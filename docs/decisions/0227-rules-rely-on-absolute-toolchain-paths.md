# 0227. Build rules rely on the engine's absolute toolchain paths

- Status: Accepted
- Date: 2026-12-07

## Context

[0146](0146-sindri-remote-toolchain-launcher.md) made Sindri set every `SINDRI_TOOLCHAIN_<NAME>` and toolchain `PATH` entry to an absolute path in every action: locally from `mountRoot` (the sandbox's `_toolchains/<name>`, or `/sindri/toolchains/<name>` under bwrap), in run targets from the store's absolute root, and remotely through the engine launcher. The rules still carried their own workarounds from before, which became no-ops: `Action.script` made every `SINDRI_TOOLCHAIN_<NAME>` a command names absolute against `$PWD` (`absolute_toolchain`), and the `AbsolutePath` step, in every Zig action, rewrote each relative `PATH` entry against `$PWD`. 0146 left their removal for a change that would change those action keys anyway (hoddmimir issue 766).

## Decision

- **Remove both workarounds.** `Action.script` no longer adds a `case` line per toolchain, and the `AbsolutePath` step is gone from `Action.Step` and from `Zig.prelude`. A rule uses `SINDRI_TOOLCHAIN_<NAME>` and `PATH` as the engine sets them.
- **Accept one cold rebuild.** Every action whose script contained either piece gets a new local and remote-cache key once. The owner approved it rather than waiting for another key-changing change.

## Alternatives rejected

- **Keep them until another change changes the keys** (0146's choice): they cost a line per toolchain and a `PATH` loop in every Zig script, their tests and README text described a case the engine no longer produces, and no such change was scheduled.

## Consequences

- Scripts are shorter, and the Bun, Buf, npm and Zig actions that referenced a toolchain rebuild once.
- Remote execution of the Zig actions and of commands that take a toolchain root now needs a Sindri with 0146's launcher. With an older one, such an action loses its toolchain when it changes directory, as Bun and Rust actions already did before 0146. Local execution never had relative values.

## Links

- hoddmimir issue 766
- [0146](0146-sindri-remote-toolchain-launcher.md), [0126](0126-typed-command-construction.md)
- `libs/roc/build-rules/platform/Action.roc`, `libs/roc/build-rules/platform/Zig.roc`
