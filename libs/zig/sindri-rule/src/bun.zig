const std = @import("std");
const root = @import("root.zig");
const action = @import("action.zig");
const attr = @import("attr.zig");
const cmd_mod = @import("cmd.zig");
const target = @import("target.zig");
const store_mod = @import("store.zig");
const Context = root.Context;
const Error = root.Error;
const Input = root.Input;
const Output = root.Output;
const Provider = root.Provider;
const StoreRequest = root.StoreRequest;
const Cmd = cmd_mod.Cmd;
const Arg = cmd_mod.Arg;
const Step = action.Step;

pub const toolchains = [_][]const u8{"bun"};

pub const store_plugin = "typescript";

pub const store_role = "bun_packages";

pub const lock_file = "bun.lock";

pub const workspace_provider_name = "BunWorkspaceInfo";

pub const pass_through_env = [_][]const u8{ "PATH", "HOME", "TMPDIR", "TERM", "NO_COLOR", "FORCE_COLOR", "BUN_*" };

pub const scripts_mount = "rule_scripts";

pub const workspace_install: Step = .{ .run_to_stderr = .{
    .program = "bun",
    .arguments = &.{
        .{ .toolchain_path = .{ .name = scripts_mount, .path = "workspace-lock.ts" } },
        .{ .lit = "bun" },
        .{ .lit = "install" },
        .{ .lit = "--frozen-lockfile" },
    },
} };

pub const run_toolchains = toolchains ++ .{scripts_mount};

pub fn workspaceProvider(ctx: *Context, store: []const u8) Error!Provider {
    return .{ .name = workspace_provider_name, .fields = try ctx.list(root.ProviderField, &.{.{ .key = "store", .value = .{ .string = store } }}) };
}

pub fn workspaceOfTarget(ctx: *Context, input: Input) Error!Output {
    if (!root.contains(input.srcs, lock_file)) return ctx.fail("bun_workspace needs bun.lock among its srcs", .{});
    var out = try target.sourceGroup(ctx, input);
    out.providers = try ctx.concat(Provider, &.{ out.providers, &.{try workspaceProvider(ctx, input.label)} });
    return store_mod.addDefinition(ctx, out, try store_mod.define(ctx, input, store_plugin, &.{lock_file}));
}

pub fn workspaceStore(ctx: *Context, input: Input) Error!?[]const u8 {
    var found: ?[]const u8 = null;
    for (input.deps) |dep| {
        const p = target.provider(dep, workspace_provider_name) orelse continue;
        const field = target.providerField(p, "store") orelse return ctx.fail("dep {s} has a malformed {s} provider", .{ dep.label, workspace_provider_name });
        if (field != .string) return ctx.fail("dep {s} has a malformed {s} provider", .{ dep.label, workspace_provider_name });
        const label = field.string;
        if (label.len == 0) continue;
        if (found) |f| {
            if (!std.mem.eql(u8, f, label)) return ctx.fail("deps reach two Bun workspaces: {s} and {s}", .{ f, label });
        } else found = label;
    }
    return found;
}

pub fn forwardWorkspace(ctx: *Context, input: Input, out: Output) Error!Output {
    var result = out;
    const store = try workspaceStore(ctx, input) orelse "";
    result.providers = try ctx.concat(Provider, &.{ out.providers, &.{try workspaceProvider(ctx, store)} });
    return result;
}

pub fn installStores(ctx: *Context, input: Input) Error![]const StoreRequest {
    const label = try workspaceStore(ctx, input) orelse return ctx.fail("this target installs Bun packages, but its deps reach no Bun workspace: add the workspace's bun_workspace target (//:bun-workspace at the workspace root) to its deps", .{});
    return ctx.list(StoreRequest, &.{.{ .role = store_role, .label = label }});
}

pub const RunSpec = struct {
    steps: []const Step,
    extra_env: []const []const u8 = &.{},
};

pub fn runTarget(ctx: *Context, input: Input, spec: RunSpec) Error!Output {
    return runTargetWithToolchains(ctx, input, spec, &.{});
}

pub fn runTargetWithToolchains(ctx: *Context, input: Input, spec: RunSpec, extra_toolchains: []const []const u8) Error!Output {
    return target.runTarget(ctx, input, .{
        .entrypoint = try action.render(ctx, try ctx.concat(Step, &.{ &.{workspace_install}, spec.steps }), .workspace),
        .pass_through_env = try ctx.concat([]const u8, &.{ &pass_through_env, spec.extra_env }),
        .toolchains = try runToolchains(ctx, extra_toolchains),
    });
}

pub fn runToolchains(ctx: *Context, extra: []const []const u8) Error![]const []const u8 {
    for (extra) |n| if (std.mem.eql(u8, n, scripts_mount)) return ctx.concat([]const u8, &.{ &toolchains, extra });
    return ctx.concat([]const u8, &.{ &toolchains, extra, &.{scripts_mount} });
}

pub fn scriptOrEntryTarget(ctx: *Context, input: Input) Error!Output {
    return scriptOrEntryTargetWith(ctx, input, &.{});
}

pub fn scriptOrEntryTargetWith(ctx: *Context, input: Input, first_steps: []const Step) Error!Output {
    const extra_env = try attr.optionalStringList(ctx, input, "pass_through_env");
    const extra_toolchains = try attr.optionalStringList(ctx, input, "toolchains");
    const steps = try scriptOrEntrySteps(ctx, input);
    return runTargetWithToolchains(ctx, input, .{ .steps = try ctx.concat(Step, &.{ first_steps, steps }), .extra_env = extra_env }, extra_toolchains);
}

pub fn scriptOrEntrySteps(ctx: *Context, input: Input) Error![]const Step {
    var steps: std.ArrayList(Step) = .empty;
    if (attr.strictString(input, "package_name")) |name| {
        const build = try (try (try (try Cmd.init("bun").arg(ctx, "run")).opt(ctx, "--filter", try ctx.print("{s}^...", .{name}))).flag(ctx, "--if-present")).arg(ctx, "build");
        try steps.append(ctx.arena, .{ .run_to_stderr = build });
    } else |err| switch (err) {
        error.Absent => {},
        error.NotAString => return ctx.fail("attribute 'package_name' must be a string", .{}),
    }
    const run = if (attr.string(input, "script")) |name|
        (try (try Cmd.init("bun").arg(ctx, "run")).arg(ctx, name)).inDir(input.pkg)
    else if (attr.string(input, "entry_point")) |entry|
        try Cmd.init("bun").input(ctx, try target.workspacePath(ctx, input, entry))
    else
        Cmd.init("bun");
    try steps.append(ctx.arena, .{ .run = try run.rest(ctx) });
    return steps.items;
}

pub fn scriptTarget(ctx: *Context, input: Input, script: []const u8, args: []const []const u8) Error!Output {
    const lits = try ctx.arena.alloc(Arg, args.len);
    for (args, lits) |a, *l| l.* = .{ .lit = a };
    const run = try (try (try Cmd.init("bun").input(ctx, script)).args(ctx, lits)).rest(ctx);
    return target.runTarget(ctx, input, .{
        .entrypoint = try action.render(ctx, &.{.{ .run = run }}, .workspace),
        .pass_through_env = &pass_through_env,
        .toolchains = &toolchains,
    });
}

pub const CachedSpec = struct {
    steps: []const Step,
    install: bool,
    extra_outputs: []const []const u8 = &.{},
};

pub fn cachedTarget(ctx: *Context, input: Input, spec: CachedSpec) Error!Output {
    const requests: []const StoreRequest = if (spec.install) try installStores(ctx, input) else &.{};
    const built = try (try (try (try (try action.Action.init(0)
        .steps(ctx, try actionPrelude(ctx, spec.install)))
        .steps(ctx, spec.steps))
        .toolchains(ctx, &toolchains))
        .stores(ctx, requests))
        .extraOutputs(ctx, spec.extra_outputs);
    const act = try built.build(ctx);
    const copy: []const Step = if (act.outputs.len == 0) &.{} else try ctx.list(Step, &.{.{ .copy_to_workspace = act.outputs }});
    const replay = try ctx.concat(Step, &.{ copy, &.{ .stop_unless_args, workspace_install }, spec.steps });
    return target.cachedOutput(ctx, input, act, .{
        .entrypoint = try action.render(ctx, replay, .workspace),
        .pass_through_env = &pass_through_env,
        .input_depset = 1,
        .toolchains = &run_toolchains,
        .stops_without_args = action.stopsWithoutArgs(replay),
    });
}

pub fn actionPrelude(ctx: *Context, install: bool) Error![]const Step {
    const base = [_]Step{
        .{ .scratch = &.{"HOME"} },
        .{ .require_files = .{ .files = &.{ "package.json", "bun.lock", "bunfig.toml" }, .hint = "add //:bun-workspace to this target's deps" } },
    };
    return ctx.concat(Step, &.{ &base, if (install) &.{.bun_offline_install} else &.{} });
}

pub fn typeCheck(ctx: *Context, tsconfigs: []const []const u8) Error![]const Step {
    const check = try (try (try Cmd.init("bun").arg(ctx, "check")).flag(ctx, "--build")).flag(ctx, "-p");
    const steps = try ctx.arena.alloc(Step, tsconfigs.len + 1);
    for (tsconfigs, steps[0..tsconfigs.len]) |t, *s| s.* = .{ .run = try check.input(ctx, t) };
    steps[tsconfigs.len] = .{ .run_each = .{ .cmd = check, .items = try ctx.list(Arg, &.{.rest}) } };
    return steps;
}

pub fn tsconfigArgs(ctx: *Context, input: Input) Error![]const []const u8 {
    const tsconfigs = try attr.optionalStringList(ctx, input, "tsconfigs");
    return if (tsconfigs.len == 0) ctx.list([]const u8, &.{"tsconfig.json"}) else tsconfigs;
}

pub fn pathsOrRoot(ctx: *Context, input: Input) Error![]const []const u8 {
    const paths = try attr.optionalStringList(ctx, input, "paths");
    return if (paths.len == 0) ctx.list([]const u8, &.{"."}) else paths;
}

pub fn workspaceCheck(ctx: *Context, input: Input, steps: []const Step) Error!Output {
    return target.asWorkspace(ctx, try target.asCheck(ctx, try runTarget(ctx, input, .{ .steps = steps })));
}

pub fn hermetic(ctx: *Context, input: Input) Error!bool {
    return attr.boolOr(ctx, input, "hermetic", true);
}

pub const CachedOrRunSpec = struct {
    steps: []const Step,
    install: bool,
    extra_outputs: []const []const u8 = &.{},
    extra_env: []const []const u8 = &.{},
};

pub fn cachedOrRun(ctx: *Context, input: Input, cached: bool, spec: CachedOrRunSpec) Error!Output {
    return if (cached)
        cachedTarget(ctx, input, .{ .steps = spec.steps, .install = spec.install, .extra_outputs = spec.extra_outputs })
    else
        runTarget(ctx, input, .{ .steps = spec.steps, .extra_env = spec.extra_env });
}

pub const Commands = struct {
    action: ?[]const []const u8,
    entrypoint: []const []const u8,
};

pub fn commandsOf(ctx: *Context, out: Output) Error!Commands {
    const spec = out.run_spec orelse return ctx.fail("not a Bun target", .{});
    return switch (out.actions.len) {
        0 => .{ .action = null, .entrypoint = spec.entrypoint },
        1 => .{ .action = out.actions[0].argv, .entrypoint = spec.entrypoint },
        else => ctx.fail("not a Bun target", .{}),
    };
}

const testing = @import("testing.zig");

fn expectArgv(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqualDeep(expected, actual);
}

fn sh(script: []const u8) [4][]const u8 {
    return .{ "/bin/sh", "-c", script, "--" };
}

fn workspaceDep(ctx: *Context, label: []const u8, store: []const u8) !root.Dep {
    return .{ .label = label, .providers = try ctx.list(Provider, &.{
        .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 11 } }} },
        try workspaceProvider(ctx, store),
    }) };
}

test "workspaceStore finds the one Bun workspace among the direct deps, ignoring deps that reach none" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try std.testing.expectEqual(@as(?[]const u8, null), try workspaceStore(ctx, .{}));
    try std.testing.expectEqual(@as(?[]const u8, null), try workspaceStore(ctx, .{ .deps = &.{try workspaceDep(ctx, "//libs/ts/a:a", "")} }));
    const found = try workspaceStore(ctx, .{ .deps = &.{
        try workspaceDep(ctx, "//libs/ts/a:a", ""),
        try workspaceDep(ctx, "//:bun-workspace", "//:bun-workspace"),
        try workspaceDep(ctx, "//libs/ts/b:b", "//:bun-workspace"),
    } });
    try std.testing.expectEqualStrings("//:bun-workspace", found.?);
}

test "workspaceStore fails when the deps reach two Bun workspaces or carry a malformed provider" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try std.testing.expectError(error.RuleFailed, workspaceStore(ctx, .{ .deps = &.{
        try workspaceDep(ctx, "//:bun-workspace", "//:bun-workspace"),
        try workspaceDep(ctx, "//other:lib", "//other:bun-workspace"),
    } }));
    try std.testing.expectEqualStrings("deps reach two Bun workspaces: //:bun-workspace and //other:bun-workspace", ctx.message);
    const malformed: root.Dep = .{ .label = "//x:y", .providers = &.{.{ .name = "BunWorkspaceInfo", .fields = &.{.{ .key = "store", .value = .{ .boolean = true } }} }} };
    try std.testing.expectError(error.RuleFailed, workspaceStore(ctx, .{ .deps = &.{malformed} }));
    try std.testing.expectEqualStrings("dep //x:y has a malformed BunWorkspaceInfo provider", ctx.message);
}

test "forwardWorkspace passes the deps' Bun workspace on, or an empty one when they reach none" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const lib: Input = .{ .label = "//libs/ts/a:a", .deps = &.{try workspaceDep(ctx, "//:bun-workspace", "//:bun-workspace")} };
    const forwarded = try forwardWorkspace(ctx, lib, try target.sourceGroup(ctx, lib));
    const consumer: Input = .{ .deps = &.{.{ .label = lib.label, .providers = forwarded.providers }} };
    try std.testing.expectEqualStrings("//:bun-workspace", (try workspaceStore(ctx, consumer)).?);
    const alone = try forwardWorkspace(ctx, .{}, try target.sourceGroup(ctx, .{}));
    try std.testing.expectEqualDeep(try workspaceProvider(ctx, ""), alone.providers[1]);
    try std.testing.expectEqual(@as(?[]const u8, null), try workspaceStore(ctx, .{ .deps = &.{.{ .label = "//x:x", .providers = alone.providers }} }));
}

test "an installing cachedTarget fails at analysis when no dep reaches a Bun workspace" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try std.testing.expectError(error.RuleFailed, cachedTarget(ctx, .{}, .{ .steps = &.{}, .install = true }));
    try std.testing.expectEqualStrings("this target installs Bun packages, but its deps reach no Bun workspace: add the workspace's bun_workspace target (//:bun-workspace at the workspace root) to its deps", ctx.message);
}

test "runTarget installs the workspace, then runs the steps with Bun's toolchain and environment" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try runTarget(ctx, .{ .src_artifact_ids = &.{7}, .srcs = &.{"s"} }, .{ .steps = &.{.{ .run = try Cmd.init("bun").rest(ctx) }}, .extra_env = &.{"CI"} });
    const script = "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' \"$@\"";
    try std.testing.expectEqualDeep(Output{
        .depsets = &.{.{ .direct = &.{7} }},
        .run_spec = .{ .entrypoint = &sh(script), .pass_through_env = &(pass_through_env ++ .{"CI"}), .toolchains = &.{ "bun", "rule_scripts" } },
        .providers = &.{.{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 0 } }} }},
    }, out);
}

test "cachedTarget builds in the sandbox with an offline install and replays the outputs into the workspace" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const steps = [_]Step{
        .{ .mkdir_parent = .{ .out = "dist/a" } },
        .{ .run = try (try (try Cmd.init("bun").arg(ctx, "build")).args(ctx, &.{Arg.optOf("--outfile", .{ .out = "dist/a" })})).rest(ctx) },
    };
    const out = try cachedTarget(ctx, .{ .pkg = "libs/ts/result", .name = "build", .src_artifact_ids = &.{7}, .deps = &.{try workspaceDep(ctx, "//:bun-workspace", "//:bun-workspace")} }, .{ .steps = &steps, .install = true, .extra_outputs = &.{"dist/a.map"} });
    const action_script = action.scriptLines(
        \\set -eu
        \\export TMPDIR=/tmp HOME="$PWD/.sindri-home"
        \\mkdir -p "$HOME"
        \\for sindri_f in 'package.json' 'bun.lock' 'bunfig.toml'; do
        \\  [ -f "$sindri_f" ] || { printf 'missing input %s: %s\n' "$sindri_f" 'add //:bun-workspace to this target'\''s deps' >&2; exit 1; }
        \\done
        \\BUN_CACHE="$PWD/.sindri-bun-cache"
        \\mkdir -p "$BUN_CACHE"
        \\link_packages() { [ -e "$1" ] || return 0; ln -s "$@" "$BUN_CACHE/"; }
        \\link_packages "$(cd "$SINDRI_TOOLCHAIN_BUN_PACKAGES" && pwd)"/*
        \\bun install --frozen-lockfile --offline --cache-dir "$BUN_CACHE"
        \\mkdir -p "$(dirname 'dist/a')"
        \\exec 'bun' 'build' '--outfile' 'dist/a' "$@"
    );
    const replay_script = action.scriptLines(
        \\set -eu
        \\SINDRI_OUTPUTS="$PWD"
        \\cd "$SINDRI_WORKSPACE_ROOT"
        \\mkdir -p "$(dirname 'dist/a')"
        \\rm -f 'dist/a'
        \\cp "$SINDRI_OUTPUTS"/'dist/a' 'dist/a'
        \\mkdir -p "$(dirname 'dist/a.map')"
        \\rm -f 'dist/a.map'
        \\cp "$SINDRI_OUTPUTS"/'dist/a.map' 'dist/a.map'
        \\[ "$#" -gt 0 ] || exit 0
        \\'bun' "$SINDRI_TOOLCHAIN_RULE_SCRIPTS"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2
        \\mkdir -p "$(dirname 'dist/a')"
        \\exec 'bun' 'build' '--outfile' 'dist/a' "$@"
    );
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const act = out.actions[0];
    try expectArgv(&sh(try std.mem.join(ctx.arena, "\n", action_script)), act.argv);
    try expectArgv(&.{ "dist/a", "dist/a.map" }, act.outputs);
    try expectArgv(&.{"bun"}, act.toolchains);
    try std.testing.expectEqualDeep(@as([]const StoreRequest, &.{.{ .role = "bun_packages", .label = "//:bun-workspace" }}), act.stores);
    try std.testing.expectEqualDeep(@as([]const root.EnvVar, &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }}), act.env);
    try std.testing.expectEqualDeep(@as([]const root.DepsetDecl, &.{ .{ .direct = &.{7}, .transitive = &.{11} }, .{ .generated = &.{ "dist/a", "dist/a.map" } } }), out.depsets);
    const spec = out.run_spec.?;
    try expectArgv(&sh(try std.mem.join(ctx.arena, "\n", replay_script)), spec.entrypoint);
    try std.testing.expectEqual(@as(u64, 1), spec.input_depset);
    try expectArgv(&.{ "bun", "rule_scripts" }, spec.toolchains);
    try std.testing.expectEqualDeep(@as([]const root.Provider, &.{try target.defaultInfo(ctx, 1)}), out.providers);
}

test "cachedTarget without an install needs only Bun and replays without copying" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const lint = try (try (try Cmd.init("bun").arg(ctx, "lint")).input(ctx, ".")).rest(ctx);
    const out = try cachedTarget(ctx, .{}, .{ .steps = &.{.{ .run = lint }}, .install = false });
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const act = out.actions[0];
    try expectArgv(&.{"bun"}, act.toolchains);
    try std.testing.expectEqual(@as(usize, 0), act.stores.len);
    try expectArgv(&.{}, act.outputs);
    try expectArgv(try action.render(ctx, try ctx.concat(Step, &.{ try actionPrelude(ctx, false), &.{.{ .run = lint }} }), .sandbox), act.argv);
    try expectArgv(&sh("set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n[ \"$#\" -gt 0 ] || exit 0\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'lint' '.' \"$@\""), out.run_spec.?.entrypoint);
}

test "scriptTarget runs a workspace script with literal arguments" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const spec = (try scriptTarget(ctx, .{}, "tools/rc.ts", &.{"--check"})).run_spec.?;
    try expectArgv(&sh("set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\nexec 'bun' 'tools/rc.ts' '--check' \"$@\""), spec.entrypoint);
    try expectArgv(&.{"bun"}, spec.toolchains);
}

test "typeCheck checks each tsconfig, then each extra argument" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const script = action.scriptLines(
        \\set -eu
        \\cd "$SINDRI_WORKSPACE_ROOT"
        \\'bun' 'check' '--build' '-p' 'tsconfig.json'
        \\'bun' 'check' '--build' '-p' 'tsconfig.test.json'
        \\sindri_status=0
        \\for sindri_each in "$@"; do
        \\  'bun' 'check' '--build' '-p' "$sindri_each" || { printf '%s failed for %s\n' 'bun check --build -p' "$sindri_each" >&2; sindri_status=1; }
        \\done
        \\[ "$sindri_status" -eq 0 ] || exit "$sindri_status"
    );
    try expectArgv(&sh(try std.mem.join(ctx.arena, "\n", script)), try action.render(ctx, try typeCheck(ctx, &.{ "tsconfig.json", "tsconfig.test.json" }), .workspace));
}

test "hermetic defaults to true and must be a boolean" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try std.testing.expectEqual(false, try hermetic(ctx, try t.withAttrs(.{}, &.{.{ "hermetic", .{ .bool = false } }})));
    try std.testing.expectEqual(true, try hermetic(ctx, .{}));
    try std.testing.expectError(error.RuleFailed, hermetic(ctx, try t.withAttrs(.{}, &.{.{ "hermetic", testing.str("no") }})));
    try std.testing.expectEqualStrings("attribute 'hermetic' must be a boolean", ctx.message);
}

test "scriptOrEntrySteps builds the package's dependencies, then runs its script or entry point" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const pkg: Input = .{ .pkg = "apps/web" };
    const script = try scriptOrEntrySteps(ctx, try t.withAttrs(pkg, &.{ .{ "package_name", testing.str("@m/web") }, .{ "script", testing.str("dev") } }));
    try expectArgv(&sh("set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' 'run' '--filter' '@m/web^...' '--if-present' 'build' >&2\ncd 'apps/web' && exec 'bun' 'run' 'dev' \"$@\""), try action.render(ctx, script, .workspace));
    const entry = try scriptOrEntrySteps(ctx, try t.withAttrs(pkg, &.{.{ "entry_point", testing.str("src/main.ts") }}));
    try expectArgv(&sh("set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\nexec 'bun' 'apps/web/src/main.ts' \"$@\""), try action.render(ctx, entry, .workspace));
    try std.testing.expectError(error.RuleFailed, scriptOrEntrySteps(ctx, try t.withAttrs(pkg, &.{.{ "package_name", .{ .bool = true } }})));
    try std.testing.expectEqualStrings("attribute 'package_name' must be a string", ctx.message);
}
