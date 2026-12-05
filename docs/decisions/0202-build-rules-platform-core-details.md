# 0202. Build-rules platform core: a script `exec`s its last command, absolute toolchain roots, raw JSON numbers, the host shim's memory

- Status: Accepted
- Date: 2026-12-04

## Context

The core modules of `libs/roc/build-rules/platform` (`Action.roc`, `Cmd.roc`, `Rule.roc`, `Target.roc`, `Exec.roc`, `Toolchain.roc`, `Attr.roc`, `JsonValue.roc`, `main.roc`) and its Wasm host shim (`host.zig`) are described in its README, in the Sindri README's "Rule protocol" and in decisions [0109](0109-sindri-rule-declared-providers.md), [0114](0114-sindri-built-in-behaviours.md), [0121](0121-sindri-retire-behavioural-tags.md), [0126](0126-typed-command-construction.md), [0137](0137-run-to-stderr-step.md), [0159](0159-sindri-execution-platforms.md) and [0200](0200-build-rules-toolchain-module-details.md). A few reasons were recorded only in code comments, which [0160](0160-no-code-comments.md) removes. This record keeps them; it states only what those comments said.

## Decision

- **A generated script `exec`s its last command, unless a `TempDir` or a `Script` step is in it.** The shell is replaced by a last `Run` step's command, after a `cd` into its working directory. It is not when any step made a temporary directory, because `exec` would skip the `EXIT` trap that removes it, or when a `Script` step ran, because the command may be a shell function the script defined, which `exec` cannot run.
- **Every script makes the toolchain roots its commands name absolute.** A remote worker gives toolchain roots relative to the exec root, which a command's working directory would break; [0200](0200-build-rules-toolchain-module-details.md) records the same reason for the Zig action's `PATH`.
- **`JsonValue` keeps a number as its validated source text.** Artifact and depset ids are 64-bit, and keeping the raw text lets them round-trip with no floating-point conversion.
- **The host shim prefixes every allocation with a 16-byte header holding its total size.** `roc_dealloc` gets no length, so the header lets a block be freed without one, and returned pointers stay 16-byte aligned, which every Roc layout's alignment fits in. This is the scheme hoddmimir decision 0180 records for Brokkr's shim.
- **The input buffer is static data to Roc.** `sindri_alloc` writes a refcount of 0 in the word before the buffer, so Roc never mutates or frees it; `sindri_eval` frees it after the rule returns. The output stays valid until the instance is discarded.
- **The shim follows the new compiler's layouts.** `List(U8)` is `bytes, length, capacity_or_alloc_ptr` (`RocStr` orders its fields differently), and the capacity is stored shifted left by one, its low bit marking a seamless slice.

## Alternatives rejected

- Rationale not recorded.

## Consequences

- A change to Roc's `List(U8)` layout or refcount convention breaks the shim.

## Links

- #907, #882.
- `libs/roc/build-rules/platform/Action.roc`, `JsonValue.roc`, `host.zig`.
