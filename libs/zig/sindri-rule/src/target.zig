const std = @import("std");
const root = @import("root.zig");
const Context = root.Context;
const Error = root.Error;
const Input = root.Input;
const Output = root.Output;
const Provider = root.Provider;
const ProviderValue = root.ProviderValue;
const DepsetDecl = root.DepsetDecl;
const Dep = root.Dep;

pub fn provider(dep: Dep, name: []const u8) ?Provider {
    for (dep.providers) |p| if (std.mem.eql(u8, p.name, name)) return p;
    return null;
}

pub fn providerField(p: Provider, key: []const u8) ?ProviderValue {
    for (p.fields) |f| if (std.mem.eql(u8, f.key, key)) return f.value;
    return null;
}

pub fn depFiles(ctx: *Context, input: Input) Error![]const u64 {
    var out: std.ArrayList(u64) = .empty;
    for (input.deps) |dep| {
        const info = provider(dep, "DefaultInfo") orelse continue;
        const files = providerField(info, "files") orelse continue;
        if (files == .depset) try out.append(ctx.arena, files.depset);
    }
    return out.items;
}

pub fn depProviders(
    ctx: *Context,
    comptime T: type,
    input: Input,
    name: []const u8,
    comptime decode: fn (Provider) ?T,
) Error![]const T {
    var out: std.ArrayList(T) = .empty;
    for (input.deps) |dep| {
        const p = provider(dep, name) orelse continue;
        const value = decode(p) orelse return ctx.fail("dep {s} has a malformed {s} provider", .{ dep.label, name });
        try out.append(ctx.arena, value);
    }
    return out.items;
}

pub fn srcExecPaths(ctx: *Context, input: Input) Error![]const []const u8 {
    if (input.pkg.len == 0) return input.srcs;
    const out = try ctx.arena.alloc([]const u8, input.srcs.len);
    for (input.srcs, out) |src, *o| o.* = try ctx.print("{s}/{s}", .{ input.pkg, src });
    return out;
}

pub fn qualify(ctx: *Context, input: Input, path: []const u8) Error![]const u8 {
    if (input.pkg.len == 0) return path;
    if (path.len > input.pkg.len and std.mem.startsWith(u8, path, input.pkg) and path[input.pkg.len] == '/') return path;
    return ctx.print("{s}/{s}", .{ input.pkg, path });
}

pub fn workspacePath(ctx: *Context, input: Input, path: []const u8) Error![]const u8 {
    if (input.pkg.len == 0) return path;
    if (std.mem.eql(u8, path, ".")) return input.pkg;
    return ctx.print("{s}/{s}", .{ input.pkg, path });
}

pub fn depsetFiles(input: Input, id: u64) []const []const u8 {
    for (input.depset_files) |e| if (e.key == id) return e.value;
    return &.{};
}

pub fn inputExecPaths(ctx: *Context, input: Input) Error![]const []const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    for (try depFiles(ctx, input)) |id| try all.appendSlice(ctx.arena, depsetFiles(input, id));
    try all.appendSlice(ctx.arena, try srcExecPaths(ctx, input));
    return dedup(ctx, all.items);
}

pub fn dedup(ctx: *Context, items: []const []const u8) Error![]const []const u8 {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var out: std.ArrayList([]const u8) = .empty;
    for (items) |item| {
        if ((try seen.getOrPut(ctx.arena, item)).found_existing) continue;
        try out.append(ctx.arena, item);
    }
    return out.items;
}

pub fn inputsDepset(ctx: *Context, input: Input) Error!DepsetDecl {
    return .{ .direct = input.src_artifact_ids, .transitive = try depFiles(ctx, input) };
}

pub fn externalPath(ctx: *Context, input: Input, tool: []const u8, exe: []const u8) Error![]const u8 {
    for (input.externals) |e| {
        if (!std.mem.eql(u8, e.key, tool)) continue;
        var dir = e.value;
        while (dir.len > 1 and dir[dir.len - 1] == '/') dir = dir[0 .. dir.len - 1];
        if (exe.len == 0) return dir;
        return ctx.print("{s}/{s}", .{ dir, std.mem.trimStart(u8, exe, "/") });
    }
    return ctx.fail("unknown WORKSPACE.kdl http_archive external '{s}'", .{tool});
}

pub fn defaultInfo(ctx: *Context, index: u64) Error!Provider {
    return .{ .name = "DefaultInfo", .fields = try ctx.list(root.ProviderField, &.{.{ .key = "files", .value = .{ .depset = index } }}) };
}

pub const test_info: Provider = .{ .name = "TestInfo" };

pub fn withMarker(ctx: *Context, out: Output, name: []const u8) Error!Output {
    var result = out;
    result.providers = try ctx.concat(Provider, &.{ out.providers, &.{.{ .name = name }} });
    return result;
}

pub fn asTest(ctx: *Context, out: Output) Error!Output {
    return withMarker(ctx, out, "TestInfo");
}

pub fn asCheck(ctx: *Context, out: Output) Error!Output {
    return withMarker(ctx, out, "CheckInfo");
}

pub fn asFix(ctx: *Context, out: Output) Error!Output {
    return withMarker(ctx, out, "FixInfo");
}

pub fn asPublish(ctx: *Context, out: Output) Error!Output {
    return withMarker(ctx, out, "PublishInfo");
}

pub fn asServe(ctx: *Context, out: Output) Error!Output {
    return withMarker(ctx, out, "ServeInfo");
}

pub fn asAllPackages(ctx: *Context, out: Output) Error!Output {
    return withMarker(ctx, out, "AllPackagesInfo");
}

pub fn asWorkspace(ctx: *Context, out: Output) Error!Output {
    return withMarker(ctx, out, "WorkspaceInfo");
}

pub const RunTarget = struct {
    entrypoint: []const []const u8,
    pass_through_env: []const []const u8 = &.{},
    externals: []const []const u8 = &.{},
    toolchains: []const []const u8 = &.{},
    stores: []const root.StoreRequest = &.{},
    locks: []const []const u8 = &.{},
};

pub fn runTarget(ctx: *Context, input: Input, spec: RunTarget) Error!Output {
    return .{
        .depsets = try ctx.list(DepsetDecl, &.{try inputsDepset(ctx, input)}),
        .run_spec = .{ .entrypoint = spec.entrypoint, .pass_through_env = spec.pass_through_env, .toolchains = spec.toolchains, .stores = spec.stores, .locks = spec.locks },
        .providers = try ctx.list(Provider, &.{try defaultInfo(ctx, 0)}),
        .externals = spec.externals,
    };
}

pub fn runOnTarget(out: Output) Output {
    var result = out;
    if (result.run_spec) |*spec| spec.exec = .target;
    return result;
}

pub fn onTarget(ctx: *Context, out: Output) Error!Output {
    var result = runOnTarget(out);
    const actions = try ctx.arena.dupe(root.Action, out.actions);
    for (actions) |*a| a.exec = .target;
    result.actions = actions;
    return result;
}

pub fn onTargetIf(ctx: *Context, out: Output, native: bool) Error!Output {
    return if (native) onTarget(ctx, out) else out;
}

pub fn cachedOutput(ctx: *Context, input: Input, a: root.Action, run_spec: ?root.RunSpec) Error!Output {
    return .{
        .depsets = try ctx.list(DepsetDecl, &.{ try inputsDepset(ctx, input), .{ .generated = a.outputs } }),
        .actions = try ctx.list(root.Action, &.{a}),
        .run_spec = run_spec,
        .providers = try ctx.list(Provider, &.{try defaultInfo(ctx, 1)}),
    };
}

pub fn sourceGroup(ctx: *Context, input: Input) Error!Output {
    return .{
        .depsets = try ctx.list(DepsetDecl, &.{try inputsDepset(ctx, input)}),
        .providers = try ctx.list(Provider, &.{try defaultInfo(ctx, 0)}),
    };
}

const testing = @import("testing.zig");

fn filesDep(comptime id: u64) Provider {
    return .{ .name = "DefaultInfo", .fields = &.{ .{ .key = "files", .value = .{ .depset = id } }, .{ .key = "output", .value = .{ .string = "x" } } } };
}

const sample: Input = .{
    .pkg = "libs/ts/result",
    .srcs = &.{ "index.ts", "a/b.ts" },
    .src_artifact_ids = &.{ 7, 8 },
    .deps = &.{
        .{ .label = "//a:a", .providers = &.{filesDep(5)} },
        .{ .label = "//b:b", .providers = &.{.{ .name = "OtherInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 9 } }} }} },
        .{ .label = "//c:c", .providers = &.{.{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .string = "nope" } }} }} },
        .{ .label = "//d:d", .providers = &.{filesDep(2)} },
    },
    .externals = &.{
        .{ .key = "tool_macos_arm64", .value = ".sindri/tools/tool_macos_arm64-d31a59e3b115/" },
        .{ .key = "tool_macos_arm64_v2", .value = "v2" },
    },
    .depset_files = &.{
        .{ .key = 2, .value = &.{ "libs/ts/result/index.ts", "d/two.ts", "shared.ts" } },
        .{ .key = 5, .value = &.{ "shared.ts", "a/one.ts" } },
    },
};

const root_sample: Input = blk: {
    var r = sample;
    r.pkg = "";
    break :blk r;
};

test "inputs come from the srcs and the DefaultInfo files of the deps, each path once" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try std.testing.expectEqualDeep(@as([]const u64, &.{ 5, 2 }), try depFiles(ctx, sample));
    try std.testing.expectEqualDeep(DepsetDecl{ .direct = &.{ 7, 8 }, .transitive = &.{ 5, 2 } }, try inputsDepset(ctx, sample));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "shared.ts", "a/one.ts", "libs/ts/result/index.ts", "d/two.ts", "libs/ts/result/a/b.ts" }), try inputExecPaths(ctx, sample));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "shared.ts", "a/one.ts", "libs/ts/result/index.ts", "d/two.ts", "index.ts", "a/b.ts" }), try inputExecPaths(ctx, root_sample));
}

test "run_target and source_group carry the inputs depset and DefaultInfo" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const inputs: DepsetDecl = .{ .direct = &.{ 7, 8 }, .transitive = &.{ 5, 2 } };
    const default: Provider = .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 0 } }} };
    try std.testing.expectEqualDeep(Output{ .depsets = &.{inputs}, .providers = &.{default} }, try sourceGroup(ctx, sample));
    try std.testing.expectEqualDeep(Output{
        .depsets = &.{inputs},
        .run_spec = .{ .entrypoint = &.{"x"}, .pass_through_env = &.{"PATH"}, .toolchains = &.{"bun"} },
        .providers = &.{default},
        .externals = &.{"tool"},
    }, try runTarget(ctx, sample, .{ .entrypoint = &.{"x"}, .pass_through_env = &.{"PATH"}, .externals = &.{"tool"}, .toolchains = &.{"bun"} }));
    const stored = try runTarget(ctx, sample, .{ .entrypoint = &.{"x"}, .stores = &.{.{ .role = "go_modules", .label = "//libs/go:store" }} });
    try std.testing.expectEqualDeep(@as([]const root.StoreRequest, &.{.{ .role = "go_modules", .label = "//libs/go:store" }}), stored.run_spec.?.stores);
    const group = try sourceGroup(ctx, sample);
    for ([_]struct { []const u8, *const fn (*Context, Output) Error!Output }{
        .{ "TestInfo", asTest },
        .{ "CheckInfo", asCheck },
        .{ "FixInfo", asFix },
        .{ "AllPackagesInfo", asAllPackages },
        .{ "WorkspaceInfo", asWorkspace },
    }) |case| {
        const marked = try case[1](ctx, group);
        try std.testing.expectEqualDeep(@as([]const Provider, &.{ default, .{ .name = case[0] } }), marked.providers);
    }
}

test "cachedOutput declares the action's outputs as a second depset that DefaultInfo and the run spec read" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const a: root.Action = .{ .argv = &.{"build"}, .outputs = &.{ "dist/app", "dist/app.map" } };
    const spec: root.RunSpec = .{ .entrypoint = &.{"run"}, .input_depset = 1 };
    try std.testing.expectEqualDeep(Output{
        .depsets = &.{ .{ .direct = &.{ 7, 8 }, .transitive = &.{ 5, 2 } }, .{ .generated = &.{ "dist/app", "dist/app.map" } } },
        .actions = &.{a},
        .run_spec = spec,
        .providers = &.{.{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 1 } }} }},
    }, try cachedOutput(ctx, sample, a, spec));
    try std.testing.expectEqual(@as(?root.RunSpec, null), (try cachedOutput(ctx, sample, a, null)).run_spec);
}

test "paths are qualified with the package unless they already start with it" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "libs/ts/result/index.ts", "libs/ts/result/a/b.ts" }), try srcExecPaths(ctx, sample));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "index.ts", "a/b.ts" }), try srcExecPaths(ctx, root_sample));
    try std.testing.expectEqualStrings("libs/ts/result", try workspacePath(ctx, sample, "."));
    try std.testing.expectEqualStrings("libs/ts/result/native/cli.ts", try workspacePath(ctx, sample, "native/cli.ts"));
    try std.testing.expectEqualStrings(".", try workspacePath(ctx, root_sample, "."));
    for ([_][2][]const u8{
        .{ "out.txt", "libs/ts/result/out.txt" },
        .{ "libs/ts/result/out.txt", "libs/ts/result/out.txt" },
        .{ "libs/ts/resultx/out.txt", "libs/ts/result/libs/ts/resultx/out.txt" },
        .{ "libs/ts/result", "libs/ts/result/libs/ts/result" },
    }) |case| try std.testing.expectEqualStrings(case[1], try qualify(ctx, sample, case[0]));
    try std.testing.expectEqualStrings("out.txt", try qualify(ctx, root_sample, "out.txt"));
}

test "externalPath joins an external's directory and an executable" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try std.testing.expectEqualStrings(".sindri/tools/tool_macos_arm64-d31a59e3b115/bin/tool", try externalPath(ctx, sample, "tool_macos_arm64", "/bin/tool"));
    try std.testing.expectEqualStrings("v2", try externalPath(ctx, sample, "tool_macos_arm64_v2", ""));
    try std.testing.expectError(error.RuleFailed, externalPath(ctx, sample, "nope", "tool"));
    try std.testing.expectEqualStrings("unknown WORKSPACE.kdl http_archive external 'nope'", ctx.message);
}

fn pathOf(p: Provider) ?[]const u8 {
    const v = providerField(p, "path") orelse return null;
    return if (v == .string) v.string else null;
}

test "depProviders decodes each dep's provider and names a malformed one" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const exe_a: Dep = .{ .label = "//a:a", .providers = &.{.{ .name = "ExeInfo", .fields = &.{.{ .key = "path", .value = .{ .string = "a" } }} }} };
    const exe_c: Dep = .{ .label = "//c:c", .providers = &.{.{ .name = "ExeInfo", .fields = &.{.{ .key = "path", .value = .{ .string = "c" } }} }} };
    const exe_bad: Dep = .{ .label = "//bad:x", .providers = &.{.{ .name = "ExeInfo", .fields = &.{.{ .key = "path", .value = .{ .integer = 1 } }} }} };
    var with = sample;
    with.deps = &.{ exe_a, .{ .label = "//b:b", .providers = &.{filesDep(1)} }, exe_c };
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "a", "c" }), try depProviders(ctx, []const u8, with, "ExeInfo", pathOf));
    try std.testing.expectEqual(@as(usize, 0), (try depProviders(ctx, []const u8, sample, "ExeInfo", pathOf)).len);
    with.deps = &.{ exe_a, exe_bad };
    try std.testing.expectError(error.RuleFailed, depProviders(ctx, []const u8, with, "ExeInfo", pathOf));
    try std.testing.expectEqualStrings("dep //bad:x has a malformed ExeInfo provider", ctx.message);
}
