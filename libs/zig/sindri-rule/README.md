# sindri-rule

The Zig library Sindri build rules are written with. A rule is a Zig source file, `<rules_dir>/<rule>.zig`, that Sindri compiles to a Wasm module with the pinned Zig and evaluates in Wasmtime ([decision](../../../docs/decisions/2026-12-08-sindri-rules-in-zig.md)). Every rule is written against it: this repository's rules are in [`libs/zig/build-rules`](../build-rules/README.md).

The rules directory reaches this library through `sindri-rule`, a symbolic link in `libs/zig/build-rules`; the rules archive ships `src/*.zig` under `sindri-rule/src/`.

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

- `declared_providers` is a list of string literals (`.{ ... }`, `&.{ ... }` or a typed array) in one top-level `pub const` declaration. Sindri parses it from the source with `std.zig.Ast` to select targets by provider without compiling the rule; the library compares every result against it, and a rule that declares two built-in behaviours (`TestInfo`, `CheckInfo`, `FixInfo`, `PublishInfo`, `ServeInfo`) does not compile.
- `rule` gets the decoded input and returns the output. `ctx.fail(fmt, args)` fails the rule with a message, which Sindri reports as `rule '<rule>' failed for <label>: <message>`. Everything a rule allocates comes from `ctx.arena` and lives for one evaluation.
- A rule imports `std`, `sindri_rule` and, in an overlay, helper modules (`Helper.zig`, starting with an uppercase letter). It never imports another rule.
- `test` blocks sit in the rule file. `sr.testing.Fixture` gives an arena, attribute builders (`withAttrs`, `str`, `num`, `strs`, `array`), `run`, `expectFailure` and `encode`; `sr.testing.bun_workspace` is a `//:bun-workspace` dep that provides `BunWorkspaceInfo`, for the tests of installing Bun rules.

## Modules

- `protocol`: the input and output types (`Input`, `Output`, `Action`, `RunSpec`, `StoreRequest`, `StoreDef`, `DepsetDecl`, `Provider`, `ProviderValue`, ...), `protocol_version`, and the built-in behaviours. `Input`'s defaults are an empty target, so a test builds its input as `.{ .pkg = "pkg", .srcs = ... }`.
- `json`: the input decoder (`std.json` with numbers kept as text, the first of a repeated attribute) and the output encoder, which writes the fields in the order and with the escaping Sindri's host uses.
- `attr`: reads BUILD.kdl attributes (`get`, `string`, `strictString`, `stringList`, `optionalStringList`, `requiredString`, `stringOr`, `boolOr`, `reject`, `checkMoved`, `alwaysChecks`).
- `target`: target inputs and outputs (`depFiles`, `depProviders`, `providerField`, `srcExecPaths`, `qualify`, `workspacePath`, `inputExecPaths`, `inputsDepset`, `externalPath`, `defaultInfo`, `runTarget`, `sourceGroup`, the behaviour and marker providers, `onTarget`, `runOnTarget`).
- `store`: target-defined plugin stores: the `StoreInfo` provider (`provider`, `decode`), `define(ctx, input, plugin, lockfiles)` (the `Output.store` definition, lock files among the target's srcs as workspace paths, and the provider) with `addDefinition`, and `requests(ctx, input, key)` (`role=label` entries checked against the deps' `StoreInfo`), which `Action.stores` and `target.RunTarget.stores` take.
- `cmd`, `action`, `exec`, `toolchain`: typed commands, action steps rendered to an argv, the `ExecutableInfo` provider, and the shared toolchain run targets.
- `rust`: the Rust and Cargo family's helpers: Cargo targets, the cached Cargo action and its prelude, the `RustDepsInfo`, `ZigCcRuntimeInfo` and `RustStaticLibInfo` providers.
- `bun`: the Bun family's helpers (`runTarget`, `cachedTarget`, `cachedOrRun`, `scriptOrEntryTarget`, `scriptTarget`, `typeCheck`, `workspaceCheck`, `commandsOf`, ...) and the Bun workspace: the `BunWorkspaceInfo` provider (`workspaceProvider`, `workspaceOfTarget`), `workspaceStore`, `forwardWorkspace` and `installStores` (the `bun_packages` store request of an installing action).
- `buf`: the Buf family's helpers (`generator`, `generatorToolchains`, `pluginBinaries`, `cachedTarget`, `require_workspace`).
- `zig`: the Zig family's helpers: the shared `zig build` target of `zig_test`, `zig_cache` and `zig_install` (`target`), its commands and steps, the `ZigCacheInfo` and `ZigPrefixInfo` providers, the seeds and prefix options a target gets from its deps (`seeds`, `prefixArgs`, which `zig_compile` with `target` also uses), and `nativeFlags`.
- `npm`, `release`: the `NpmPackageInfo` and `ReleaseAssetInfo` providers (`provider`, `addProvider`, `fromDeps`).
- `terraform`: the Terraform and OpenTofu rules' helpers (`moduleDir`, `tool`, `changeTarget`, `vendorTarget`, `validateStepsWith`, `cachedCheckWith`, ...).
- `entry.zig`: the Wasm root module. It exports `sindri_alloc` and `sindri_eval`, imports only `sindri.rule_error`, runs the rule under `run`, and turns a panic into `rule_error`.

A family that needs helpers of its own (Bun, Rust, Terraform, ...) adds them as a module here, `src/<family>.zig`, exported from `root.zig`.

## Tests

```sh
./sindri run //libs/zig/sindri-rule:test               # the library
./sindri run //libs/zig/build-rules/zig-tests:test      # the test blocks of every rule, and their parity goldens
./sindri run //libs/zig/sindri-rule:fmt-check
```
