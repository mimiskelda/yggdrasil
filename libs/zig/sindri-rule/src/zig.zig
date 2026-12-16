const std = @import("std");
const root = @import("root.zig");
const action = @import("action.zig");
const attr = @import("attr.zig");
const cmd_mod = @import("cmd.zig");
const rust = @import("rust.zig");
const target_mod = @import("target.zig");
const toolchain = @import("toolchain.zig");
const Context = root.Context;
const Error = root.Error;
const Input = root.Input;
const Output = root.Output;
const Provider = root.Provider;
const Cmd = cmd_mod.Cmd;
const Arg = cmd_mod.Arg;
const Step = action.Step;

pub fn nativeFlags(flags: []const []const u8) bool {
    for (flags) |f| {
        if (!std.mem.startsWith(u8, f, "-Dtarget=")) continue;
        if (std.mem.indexOf(u8, f, "macos") != null) continue;
        var parts = std.mem.splitScalar(u8, f["-Dtarget=".len..], '-');
        const native = while (parts.next()) |part| {
            if (std.mem.eql(u8, part, "native")) break true;
        } else false;
        if (!native) return false;
    }
    return true;
}

pub const InstallSpec = struct { option: []const u8, outs: []const []const u8, args: []const []const u8 };

pub const Install = union(enum) { no_install, install: InstallSpec };

pub const Spec = struct { step: []const u8, archive: []const u8, install: Install, flags: []const []const u8 = &.{} };

pub const debug_tools: root.KeyValue = .{ .key = "ZIG_DEBUG_CMD", .value = "1" };

pub const pass_through_env = [_][]const u8{ "PATH", "HOME", "TMPDIR", "TERM", "NO_COLOR", "SINDRI_*", "ZIG_*" };

pub const prefix_info_name = "ZigPrefixInfo";

pub const cache_info_name = "ZigCacheInfo";

const Installed = struct { outs: []const []const u8 = &.{}, args: []const Arg = &.{}, providers: []const Provider = &.{} };

const ToolchainOption = struct { option: []const u8, tool: []const u8 };

const PrefixInfo = struct { option: []const u8, prefix: []const u8 };

pub fn target(ctx: *Context, input: Input, spec: Spec) Error!Output {
    const prefix = try target_mod.qualify(ctx, input, input.name);
    const install: Installed = switch (spec.install) {
        .no_install => .{},
        .install => |i| blk: {
            const outs = try ctx.arena.alloc([]const u8, i.outs.len);
            for (i.outs, outs) |out, *o| o.* = try ctx.print("{s}/{s}", .{ prefix, out });
            const args = try ctx.arena.alloc(Arg, i.args.len + 1);
            args[0] = Arg.optOf("--prefix", .{ .lit = input.name });
            for (i.args, args[1..]) |a, *o| o.* = .{ .lit = a };
            break :blk .{ .outs = outs, .args = args, .providers = try ctx.list(Provider, &.{try prefixInfo(ctx, i.option, prefix)}) };
        },
    };
    const builds_only = spec.archive.len != 0 or install.providers.len != 0;
    const hermetic = if (builds_only) true else try attr.boolOr(ctx, input, "hermetic", true);
    const network = try attr.boolOr(ctx, input, "requires_network", false);
    const extra = try attr.optionalStringList(ctx, input, "toolchains");
    const option_entries = try attr.optionalStringList(ctx, input, "toolchain_options");
    const options = try ctx.arena.alloc(ToolchainOption, option_entries.len);
    for (option_entries, options) |entry, *o| o.* = try parseOption(ctx, entry);
    const toolchains = try toolchainList(ctx, extra, options);
    const zig_links = try rust.zigLinks(ctx, input);
    const links = try ctx.arena.alloc(Arg, zig_links.len);
    for (zig_links, links) |l, *a| a.* = Arg.optEqOf(try ctx.print("-D{s}", .{l.option}), .{ .in = l.archive });
    const prefixes = try prefixArgs(ctx, input);
    const cache_seeds = try seeds(ctx, input);
    const toolchain_args = try ctx.arena.alloc(Arg, options.len);
    for (options, toolchain_args) |o, *a| a.* = Arg.optEqOf(try ctx.print("-D{s}", .{o.option}), .{ .toolchain = o.tool });
    const flag_args = try ctx.arena.alloc(Arg, spec.flags.len);
    for (spec.flags, flag_args) |f, *a| a.* = .{ .lit = f };
    const zig_build = try (try (try build(ctx, input.pkg, spec.step)).args(ctx, links)).args(ctx, flag_args);
    const run_cmd = try (try zig_build.args(ctx, toolchain_args)).rest(ctx);
    if (!hermetic) {
        return target_mod.runTarget(ctx, input, .{
            .entrypoint = try action.render(ctx, &.{.{ .run = run_cmd }}, .workspace),
            .pass_through_env = &pass_through_env,
            .toolchains = toolchains,
        });
    }
    const cache_steps: []const Step = if (spec.archive.len == 0) &.{} else try archiveSteps(ctx, spec.archive);
    const action_cmd = try (try (try zig_build.args(ctx, prefixes)).args(ctx, toolchain_args)).args(ctx, install.args);
    const steps = try ctx.concat(Step, &.{
        try prelude(ctx, cache_seeds),
        &.{ .{ .run = try fetch(ctx, input.pkg) }, .{ .run = action_cmd } },
        cache_steps,
    });
    var built = try (try (try action.Action.init(0).steps(ctx, steps)).toolchains(ctx, toolchains)).extraOutputs(ctx, install.outs);
    built = try built.env(ctx, debug_tools.key, debug_tools.value);
    if (spec.archive.len != 0) built = try built.env(ctx, rust.zig_cache_epoch.key, rust.zig_cache_epoch.value);
    var a = try built.build(ctx);
    if (network) a.platform_properties = try ctx.list(root.KeyValue, &.{.{ .key = "requires-network", .value = "true" }});
    const replay = [_]Step{ .stop_unless_args, .{ .run = run_cmd } };
    var out = try target_mod.cachedOutput(ctx, input, a, if (builds_only) null else .{
        .entrypoint = try action.render(ctx, &replay, .workspace),
        .pass_through_env = &pass_through_env,
        .input_depset = 1,
        .toolchains = toolchains,
        .stops_without_args = action.stopsWithoutArgs(&replay),
    });
    const cache_providers: []const Provider = if (spec.archive.len == 0) &.{} else try ctx.list(Provider, &.{try cacheInfo(ctx, spec.archive)});
    out.providers = try ctx.concat(Provider, &.{ out.providers, cache_providers, install.providers });
    return out;
}

pub fn seeds(ctx: *Context, input: Input) Error![]const []const u8 {
    return target_mod.depProviders(ctx, []const u8, input, cache_info_name, decodeCacheInfo);
}

pub fn prefixArgs(ctx: *Context, input: Input) Error![]const Arg {
    const infos = try target_mod.depProviders(ctx, PrefixInfo, input, prefix_info_name, decodePrefixInfo);
    const args = try ctx.arena.alloc(Arg, infos.len);
    for (infos, args) |p, *a| a.* = Arg.optEqOf(try ctx.print("-D{s}", .{p.option}), .{ .in = p.prefix });
    return args;
}

pub fn build(ctx: *Context, pkg: []const u8, step: []const u8) Error!Cmd {
    return (try (try (try Cmd.init("zig").arg(ctx, "build")).arg(ctx, step)).opt(ctx, "--summary", "all")).inDir(pkg);
}

pub fn fetch(ctx: *Context, pkg: []const u8) Error!Cmd {
    return (try (try Cmd.init("zig").arg(ctx, "build")).flag(ctx, "--fetch")).inDir(pkg);
}

pub fn prelude(ctx: *Context, archives: []const []const u8) Error![]const Step {
    const out = try ctx.arena.alloc(Step, archives.len + 1);
    out[0] = .{ .scratch = &.{ "HOME", "ZIG_GLOBAL_CACHE_DIR" } };
    for (archives, out[1..]) |archive, *s| s.* = .{ .untar = .{ .archive = .{ .in = archive }, .dir = "$ZIG_GLOBAL_CACHE_DIR" } };
    return out;
}

pub fn archiveSteps(ctx: *Context, archive: []const u8) Error![]const Step {
    return ctx.list(Step, &.{
        .{ .script = .{ .lines = &.{"rm -rf \"$ZIG_GLOBAL_CACHE_DIR/tmp\""} } },
        .{ .tar = .{ .dir = "$ZIG_GLOBAL_CACHE_DIR", .archive = .{ .out = archive } } },
    });
}

pub fn cacheInfo(ctx: *Context, archive: []const u8) Error!Provider {
    return .{ .name = cache_info_name, .fields = try ctx.list(root.ProviderField, &.{.{ .key = "archive", .value = .{ .string = archive } }}) };
}

pub fn prefixInfo(ctx: *Context, option: []const u8, prefix: []const u8) Error!Provider {
    return .{ .name = prefix_info_name, .fields = try ctx.list(root.ProviderField, &.{
        .{ .key = "option", .value = .{ .string = option } },
        .{ .key = "prefix", .value = .{ .string = prefix } },
    }) };
}

fn stringField(p: Provider, key: []const u8) ?[]const u8 {
    const v = target_mod.providerField(p, key) orelse return null;
    return if (v == .string) v.string else null;
}

fn decodePrefixInfo(p: Provider) ?PrefixInfo {
    return .{ .option = stringField(p, "option") orelse return null, .prefix = stringField(p, "prefix") orelse return null };
}

fn decodeCacheInfo(p: Provider) ?[]const u8 {
    return stringField(p, "archive");
}

fn parseOption(ctx: *Context, entry: []const u8) Error!ToolchainOption {
    if (std.mem.count(u8, entry, "=") == 1) {
        const eq = std.mem.indexOfScalar(u8, entry, '=').?;
        const option = entry[0..eq];
        const tool = entry[eq + 1 ..];
        if (isOption(option) and toolchain.isName(tool)) return .{ .option = option, .tool = tool };
    }
    return ctx.fail("attribute 'toolchain_options' entries must be '<option>=<toolchain>', got '{s}'", .{entry});
}

fn toolchainList(ctx: *Context, extra: []const []const u8, options: []const ToolchainOption) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const tools = try ctx.arena.alloc([]const u8, options.len);
    for (options, tools) |o, *t| t.* = o.tool;
    for (try ctx.concat([]const u8, &.{ &.{"zig"}, extra, tools })) |tool| {
        if (!toolchain.isName(tool)) return ctx.fail("attribute 'toolchains' must name WORKSPACE.kdl toolchains, got '{s}'", .{tool});
        if (!root.contains(out.items, tool)) try out.append(ctx.arena, tool);
    }
    return out.items;
}

fn isOption(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |b| if (!(isLower(b) or (b >= 'A' and b <= 'Z') or isDigit(b) or b == '_' or b == '-' or b == '.')) return false;
    return true;
}

fn isLower(b: u8) bool {
    return b >= 'a' and b <= 'z';
}

fn isDigit(b: u8) bool {
    return b >= '0' and b <= '9';
}

const testing = @import("testing.zig");

const kdl_input: Input = .{ .pkg = "libs/zig/kdl", .name = "test", .deps = &.{.{ .label = "//libs/zig/kdl:lib", .providers = &.{defaultInfo(6)} }} };

fn defaultInfo(comptime id: u64) Provider {
    return comptime .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = id } }} };
}

fn testTarget(ctx: *Context, input: Input) Error!Output {
    return target(ctx, input, .{ .step = "test", .archive = "", .install = .no_install });
}

fn scriptArgv(ctx: *Context, lines: []const []const u8) Error![]const []const u8 {
    return ctx.list([]const u8, &.{ "/bin/sh", "-c", try std.mem.join(ctx.arena, "\n", lines), "--" });
}

fn appAttrs(t: *testing.Fixture) ![]const struct { []const u8, root.Value } {
    return t.ctx.arena.dupe(struct { []const u8, root.Value }, &.{
        .{ "toolchains", try t.strs(&.{ "roc", "zig" }) },
        .{ "toolchain_options", try t.strs(&.{"wasmtime-prefix=wasmtime"}) },
        .{ "requires_network", .{ .bool = true } },
    });
}

fn appInput(t: *testing.Fixture) !Input {
    const ctx = &t.ctx;
    const deps = try ctx.list(root.Dep, &.{
        .{ .label = "//libs/rust/ffi:ffi", .providers = try ctx.list(Provider, &.{ defaultInfo(2), try rust.staticLibProvider(ctx, .{ .archive = "dist/libffi.a", .option = "rust-ffi", .target = "", .libraries = &.{} }) }) },
        .{ .label = "//libs/zig/curl:c-libs", .providers = try ctx.list(Provider, &.{ defaultInfo(3), try prefixInfo(ctx, "curl-prebuilt", "libs/zig/curl/c-libs") }) },
        .{ .label = "//libs/zig/curl:zig-cache", .providers = try ctx.list(Provider, &.{ defaultInfo(4), try cacheInfo(ctx, "libs/zig/curl/zig-cache.tar.xz") }) },
    });
    return t.withAttrs(.{ .pkg = "apps/app", .name = "test", .deps = deps }, try appAttrs(t));
}

const test_action_lines = action.scriptLines(
    \\set -eu
    \\export TMPDIR=/tmp HOME="$PWD/.sindri-home" ZIG_GLOBAL_CACHE_DIR="$PWD/.sindri-zig-cache"
    \\mkdir -p "$HOME" "$ZIG_GLOBAL_CACHE_DIR"
    \\mkdir -p "$ZIG_GLOBAL_CACHE_DIR"
    \\tar -xf 'libs/zig/curl/zig-cache.tar.xz' -C "$ZIG_GLOBAL_CACHE_DIR"
    \\(cd 'apps/app' && 'zig' 'build' '--fetch')
    \\cd 'apps/app' && exec 'zig' 'build' 'test' '--summary' 'all' '-Drust-ffi=../../dist/libffi.a' '-Dcurl-prebuilt=../../libs/zig/curl/c-libs' '-Dwasmtime-prefix='"$SINDRI_TOOLCHAIN_WASMTIME"
);

const cache_action_lines = action.scriptLines(
    \\set -eu
    \\export TMPDIR=/tmp HOME="$PWD/.sindri-home" ZIG_GLOBAL_CACHE_DIR="$PWD/.sindri-zig-cache"
    \\mkdir -p "$HOME" "$ZIG_GLOBAL_CACHE_DIR"
    \\mkdir -p "$ZIG_GLOBAL_CACHE_DIR"
    \\tar -xf 'libs/zig/curl/zig-cache.tar.xz' -C "$ZIG_GLOBAL_CACHE_DIR"
    \\(cd 'apps/app' && 'zig' 'build' '--fetch')
    \\(cd 'apps/app' && 'zig' 'build' 'test' '--summary' 'all' '-Drust-ffi=../../dist/libffi.a' '-Dcurl-prebuilt=../../libs/zig/curl/c-libs' '-Dwasmtime-prefix='"$SINDRI_TOOLCHAIN_WASMTIME")
    \\rm -rf "$ZIG_GLOBAL_CACHE_DIR/tmp"
    \\mkdir -p "$(dirname 'apps/app/zig-cache.tar.xz')"
    \\tar -cJf 'apps/app/zig-cache.tar.xz' -C "$ZIG_GLOBAL_CACHE_DIR" .
);

const test_run_lines = action.scriptLines(
    \\set -eu
    \\cd "$SINDRI_WORKSPACE_ROOT"
    \\[ "$#" -gt 0 ] || exit 0
    \\cd 'apps/app' && exec 'zig' 'build' 'test' '--summary' 'all' '-Drust-ffi=../../dist/libffi.a' '-Dwasmtime-prefix='"$SINDRI_TOOLCHAIN_WASMTIME" "$@"
);

test "a hermetic zig build test runs in a cached action with a workspace re-run" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try testTarget(ctx, kdl_input);
    try std.testing.expectEqualDeep(@as([]const root.DepsetDecl, &.{ .{ .transitive = &.{6} }, .{} }), out.depsets);
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    try std.testing.expectEqualDeep(try scriptArgv(ctx, &.{ "set -eu", "export TMPDIR=/tmp HOME=\"$PWD/.sindri-home\" ZIG_GLOBAL_CACHE_DIR=\"$PWD/.sindri-zig-cache\"", "mkdir -p \"$HOME\" \"$ZIG_GLOBAL_CACHE_DIR\"", "(cd 'libs/zig/kdl' && 'zig' 'build' '--fetch')", "cd 'libs/zig/kdl' && exec 'zig' 'build' 'test' '--summary' 'all'" }), a.argv);
    try std.testing.expectEqual(@as(usize, 0), a.outputs.len);
    try std.testing.expectEqualDeep(@as([]const root.EnvVar, &.{ .{ .key = "PATH", .value = "/usr/bin:/bin" }, debug_tools }), a.env);
    try std.testing.expectEqual(@as(usize, 0), a.platform_properties.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"zig"}), a.toolchains);
    const spec = out.run_spec.?;
    try std.testing.expectEqualDeep(try scriptArgv(ctx, &.{ "set -eu", "cd \"$SINDRI_WORKSPACE_ROOT\"", "[ \"$#\" -gt 0 ] || exit 0", "cd 'libs/zig/kdl' && exec 'zig' 'build' 'test' '--summary' 'all' \"$@\"" }), spec.entrypoint);
    try std.testing.expectEqual(@as(u64, 1), spec.input_depset);
    try std.testing.expect(spec.stops_without_args);
    try std.testing.expect(root.contains(spec.pass_through_env, "SINDRI_*"));
    try std.testing.expectEqualDeep(@as([]const Provider, &.{defaultInfo(1)}), out.providers);
}

test "hermetic false runs zig build in the workspace" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try testTarget(ctx, try t.withAttrs(kdl_input, &.{.{ "hermetic", .{ .bool = false } }}));
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    try std.testing.expectEqualDeep(@as([]const root.DepsetDecl, &.{.{ .transitive = &.{6} }}), out.depsets);
    const spec = out.run_spec.?;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"zig"}), spec.toolchains);
    try std.testing.expectEqual(@as(u64, 0), spec.input_depset);
    try std.testing.expect(!spec.stops_without_args);
    try std.testing.expectEqualDeep(try scriptArgv(ctx, &.{ "set -eu", "cd \"$SINDRI_WORKSPACE_ROOT\"", "cd 'libs/zig/kdl' && exec 'zig' 'build' 'test' '--summary' 'all' \"$@\"" }), spec.entrypoint);
}

test "links, prefixes, seeds, toolchains and the network reach the action" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try testTarget(ctx, try appInput(&t));
    try std.testing.expectEqualDeep(@as([]const u64, &.{ 2, 3, 4 }), out.depsets[0].transitive);
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    const spec = out.run_spec.?;
    try std.testing.expectEqualDeep(try scriptArgv(ctx, test_action_lines), a.argv);
    try std.testing.expectEqualDeep(try scriptArgv(ctx, test_run_lines), spec.entrypoint);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "zig", "roc", "wasmtime" }), a.toolchains);
    try std.testing.expectEqualDeep(a.toolchains, spec.toolchains);
    try std.testing.expectEqualDeep(@as([]const root.KeyValue, &.{.{ .key = "requires-network", .value = "true" }}), a.platform_properties);
}

test "an archive makes a build-only cache action" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    var input = try t.withAttrs(try appInput(&t), try ctx.concat(struct { []const u8, root.Value }, &.{ try appAttrs(&t), &.{.{ "hermetic", .{ .bool = false } }} }));
    input.name = "zig-cache";
    const out = try target(ctx, input, .{ .step = "test", .archive = "apps/app/zig-cache.tar.xz", .install = .no_install });
    try std.testing.expectEqual(@as(usize, 2), out.depsets.len);
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    try std.testing.expect(out.run_spec == null);
    const a = out.actions[0];
    try std.testing.expectEqualDeep(try scriptArgv(ctx, cache_action_lines), a.argv);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"apps/app/zig-cache.tar.xz"}), a.outputs);
    try std.testing.expectEqualDeep(@as([]const root.EnvVar, &.{ .{ .key = "PATH", .value = "/usr/bin:/bin" }, debug_tools, rust.zig_cache_epoch }), a.env);
    try std.testing.expectEqualDeep(a.outputs, out.depsets[1].generated);
    try std.testing.expectEqualDeep(@as([]const Provider, &.{ defaultInfo(1), try cacheInfo(ctx, "apps/app/zig-cache.tar.xz") }), out.providers);
}

test "malformed toolchain attributes fail" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const cases = [_]struct { []const u8, root.Value, []const u8 }{
        .{ "toolchain_options", testing.str("wasmtime"), "attribute 'toolchain_options' entries must be '<option>=<toolchain>', got 'wasmtime'" },
        .{ "toolchain_options", testing.str("a=b=c"), "attribute 'toolchain_options' entries must be '<option>=<toolchain>', got 'a=b=c'" },
        .{ "toolchain_options", testing.str("opt=Wasmtime"), "attribute 'toolchain_options' entries must be '<option>=<toolchain>', got 'opt=Wasmtime'" },
        .{ "toolchain_options", testing.str("o pt=wasmtime"), "attribute 'toolchain_options' entries must be '<option>=<toolchain>', got 'o pt=wasmtime'" },
        .{ "toolchains", testing.str("../zig"), "attribute 'toolchains' must name WORKSPACE.kdl toolchains, got '../zig'" },
        .{ "requires_network", testing.str("yes"), "attribute 'requires_network' must be a boolean" },
    };
    for (cases) |c| {
        try std.testing.expectError(error.RuleFailed, testTarget(ctx, try t.withAttrs(kdl_input, &.{.{ c[0], c[1] }})));
        try std.testing.expectEqualStrings(c[2], ctx.message);
    }
}

test "a malformed cache provider fails" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    var input = kdl_input;
    input.deps = &.{.{ .label = "//bad:cache", .providers = &.{.{ .name = "ZigCacheInfo" }} }};
    try std.testing.expectError(error.RuleFailed, testTarget(ctx, input));
    try std.testing.expectEqualStrings("dep //bad:cache has a malformed ZigCacheInfo provider", ctx.message);
}

test "nativeFlags holds unless a target names another OS" {
    try std.testing.expect(nativeFlags(&.{}));
    try std.testing.expect(nativeFlags(&.{ "-Dcpu=baseline", "-Dtarget=aarch64-macos.15.0" }));
    try std.testing.expect(!nativeFlags(&.{ "-Dcpu=baseline", "-Dtarget=x86_64-linux-gnu.2.31" }));
    try std.testing.expect(nativeFlags(&.{"-Dtarget=native-linux"}));
}
