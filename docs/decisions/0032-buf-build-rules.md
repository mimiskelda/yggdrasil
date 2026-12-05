# 0032. Buf build rules: one rule per Buf command, a cached drift check over the committed gen/ tree

- Status: Accepted
- Date: 2026-11-29

## Context

`proto/BUILD.kdl` ran Buf through four `run_binary` shell wrappers around `scripts/proto.ts`. Their inputs were undeclared, so every target was tagged `ci=always` and nothing was cached, and `buf` came from mise instead of a pinned toolchain ([#269](https://github.com/mimiskelda/hoddmimir/issues/269)).

## Decision

- Three rules in `libs/roc/build-rules`, one per Buf command: `buf_lint` (a cached action), `buf_generate` (a run target that rewrites `gen/`; `check #true` makes it a cached drift check) and `buf_breaking` (a run target). `buf` is a `WORKSPACE.kdl` toolchain, pinned in `mise.toml` as well.
- The I/O part of generation (routing `buf generate` output into `gen/<lang>/<name>`, the drift comparison) stays a Bun program, `buf-generate.ts` and its pure core `buf-generate-routing.ts`, next to the rules.
- The drift check reads the committed generated code through a hand-written `gen/BUILD.kdl` target (`//gen:tree`) whose globs list the generated files explicitly and which depends on each generated package, so `--affected` sees changes Sindri attributes to those packages (their own `BUILD.kdl`, deleted files).
- `buf_breaking` stays uncached: its input is a Git ref, not a file an action can declare.

## Alternatives rejected

- One `buf` rule with a mode attribute: the three commands share little beyond the toolchain. Lint is a cached action over the protos, generate needs Bun, the plugins and `node_modules`, and breaking needs Git. A mode attribute would make most attributes valid for one mode only. The shared parts live in the `Buf` platform module instead.
- `glob "**"` in `gen/BUILD.kdl`: Bun installs `node_modules` symlinks into the generated packages and `tsc` writes `dist/` there, and Sindri globs neither skip them nor support excludes. The explicit patterns need a new entry when a vendored upstream adds a top-level directory. A missed generated file reads as missing and fails the check, so the gap is loud.
- Depending on each `gen/` package's `ts_library` instead: their `srcs` leave out their own (generated) `BUILD.kdl`, which would always read as missing. Adding it would change the generated code.
- Moving the generator into a new workspace package: it is used only by `buf_generate` and has no consumers of its own. A package would add a manifest, a release config entry and a changelog for no reader.

## Consequences

- `//proto:lint` and `//proto:generate-check` are `ci=affected` and cached. `//proto:generate` and `//proto:breaking` always run.
- A stale file that `//gen:tree`'s globs do not match (for example a stray file in a generated package) goes unnoticed by the check. `//proto:generate` still removes it.

## Links

- [#269](https://github.com/mimiskelda/hoddmimir/issues/269)
- [`libs/roc/build-rules/README.md`](../../libs/roc/build-rules/README.md), hoddmimir's `proto/README.md` (Targets) and `gen/BUILD.kdl`
