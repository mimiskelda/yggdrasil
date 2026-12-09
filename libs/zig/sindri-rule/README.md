# sindri-rule

The Zig library Sindri build rules are written with. A rule is a Zig source file, `<rules_dir>/<rule>.zig`, that Sindri compiles to a Wasm module with the pinned Zig and evaluates in Wasmtime, as it does for the Roc rules in [`libs/roc/build-rules`](../../roc/build-rules/README.md) ([decision](../../../docs/decisions/2026-12-08-sindri-rules-in-zig.md)). The rules move from Roc to Zig one family at a time; while they do, both kinds sit side by side in the same rules directory.

The rules directory reaches this library through `sindri-rule`, a symbolic link in `libs/roc/build-rules`; the rules archive ships `src/*.zig` under `sindri-rule/src/`.

## A rule

```zig
const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{"DefaultInfo"};

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const entrypoint = try sr.attr.stringList(ctx, input, "entrypoint");
    return sr.target.runTarget(ctx, input, .{ .entrypoint = entrypoint, .pass_through_env = &.{"PATH"} });
}
```

- `declared_providers` is a tuple of string literals in one `pub const` declaration starting a line. Sindri reads it from the source text to select targets by provider without compiling the rule; the library compares every result against it, and a rule that declares two built-in behaviours (`TestInfo`, `CheckInfo`, `FixInfo`, `PublishInfo`, `ServeInfo`) does not compile.
- `rule` gets the decoded input and returns the output. `ctx.fail(fmt, args)` fails the rule with a message, which Sindri reports as `rule '<rule>' failed for <label>: <message>`. Everything a rule allocates comes from `ctx.arena` and lives for one evaluation.
- A rule imports `std`, `sindri_rule` and, in an overlay, helper modules (`Helper.zig`, starting with an uppercase letter). It never imports another rule.
- `test` blocks sit in the rule file. `sr.testing.Fixture` gives an arena, attribute builders (`withAttrs`, `str`, `num`, `strs`, `array`), `run`, `expectFailure` and `encode`.

## Modules

- `protocol`: the input and output types (`Input`, `Output`, `Action`, `RunSpec`, `DepsetDecl`, `Provider`, `ProviderValue`, ...), `protocol_version`, and the built-in behaviours. `Input`'s defaults are an empty target, so a test builds its input as `.{ .pkg = "pkg", .srcs = ... }`.
- `json`: the input decoder (`std.json` with numbers kept as text, the first of a repeated attribute) and the output encoder, which writes the fields in the order and the escaping Sindri's host and the Roc platform use, so a ported rule's output is byte-identical.
- `attr`: reads BUILD.kdl attributes (`get`, `string`, `strictString`, `stringList`, `optionalStringList`, `requiredString`, `stringOr`, `boolOr`, `reject`, `checkMoved`, `alwaysChecks`).
- `target`: target inputs and outputs (`depFiles`, `depProviders`, `providerField`, `srcExecPaths`, `qualify`, `workspacePath`, `inputExecPaths`, `inputsDepset`, `externalPath`, `defaultInfo`, `runTarget`, `sourceGroup`, the behaviour and marker providers, `onTarget`, `runOnTarget`).
- `cmd`, `action`, `exec`, `toolchain`: typed commands, action steps rendered to an argv, the `ExecutableInfo` provider, and the shared toolchain run targets, as in the Roc platform's modules of the same names.
- `rust`: the Rust and Cargo family's helpers (the Roc platform's `Rust`): Cargo targets, the cached Cargo action and its prelude, the `RustDepsInfo`, `ZigCcRuntimeInfo` and `RustStaticLibInfo` providers.
- `bun`: the Bun family's helpers (`runTarget`, `cachedTarget`, `cachedOrRun`, `scriptOrEntryTarget`, `scriptTarget`, `typeCheck`, `workspaceCheck`, `commandsOf`, ...), a port of `platform/Bun.roc`.
- `buf`: the Buf family's helpers (`generator`, `generatorToolchains`, `cachedTarget`, `require_workspace`), a port of `platform/Buf.roc`.
- `zig`: the Zig family's helpers (the Roc platform's `Zig`): the shared `zig build` target of `zig_test`, `zig_cache` and `zig_install` (`target`), its commands and steps, the `ZigCacheInfo` and `ZigPrefixInfo` providers, and `nativeFlags`.
- `npm`, `release`: the `NpmPackageInfo` and `ReleaseAssetInfo` providers (`provider`, `addProvider`, `fromDeps`), ports of `platform/Npm.roc` and `platform/Release.roc`.
- `terraform`: the Terraform and OpenTofu rules' helpers (`moduleDir`, `tool`, `changeTarget`, `vendorTarget`, `validateStepsWith`, `cachedCheckWith`, ...), as in `platform/Terraform.roc`.
- `entry.zig`: the Wasm root module. It exports `sindri_alloc` and `sindri_eval`, imports only `sindri.rule_error`, runs the rule under `run`, and turns a panic into `rule_error`.

Each module mirrors the Roc platform module of the same name, so a rule ports line by line. A family that needs helpers of its own (Bun, Rust, Terraform, ...) adds them as a module here, `src/<family>.zig`, exported from `root.zig`.

## Tests

```sh
./sindri run //libs/zig/sindri-rule:test               # the library
./sindri run //libs/roc/build-rules/zig-tests:test      # the test blocks of every Zig rule
./sindri run //libs/zig/sindri-rule:fmt-check
```
