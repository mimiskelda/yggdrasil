const std = @import("std");
const root = @import("root.zig");
const action = @import("action.zig");
const target = @import("target.zig");
const Context = root.Context;
const Error = root.Error;
const Input = root.Input;
const Output = root.Output;
const Provider = root.Provider;

pub const provider_name = "ExecutableInfo";

pub const ExecInfo = struct { path: []const u8 };

pub const Step = struct {
    steps: []const action.Step,
    pass_through_env: []const []const u8 = &.{},
    toolchains: []const []const u8 = &.{},
};

pub fn provider(ctx: *Context, info: ExecInfo) Error!Provider {
    return .{ .name = provider_name, .fields = try ctx.list(root.ProviderField, &.{.{ .key = "path", .value = .{ .string = info.path } }}) };
}

pub fn addProvider(ctx: *Context, out: Output, info: ExecInfo) Error!Output {
    var result = out;
    result.providers = try ctx.concat(Provider, &.{ out.providers, &.{try provider(ctx, info)} });
    return result;
}

pub fn fromDeps(ctx: *Context, input: Input) Error!ExecInfo {
    const paths = try target.depProviders(ctx, []const u8, input, provider_name, decodePath);
    if (paths.len == 0) return ctx.fail("deps must include a target that provides {s} (for example a bun_compile target)", .{provider_name});
    const first = paths[0];
    for (paths[1..]) |p| {
        if (!std.mem.eql(u8, p, first)) return ctx.fail("deps provide different executables: '{s}' and '{s}'", .{ first, p });
    }
    return .{ .path = first };
}

pub fn runStep(ctx: *Context, input: Input, info: ExecInfo, step: Step) Error!Output {
    const out = try target.runTarget(ctx, input, .{
        .entrypoint = try action.render(ctx, step.steps, .workspace),
        .pass_through_env = try ctx.list([]const u8, step.pass_through_env),
        .toolchains = try ctx.list([]const u8, step.toolchains),
    });
    return addProvider(ctx, out, info);
}

fn decodePath(p: Provider) ?[]const u8 {
    const value = target.providerField(p, "path") orelse return null;
    return if (value == .string) value.string else null;
}

const testing = @import("testing.zig");

fn defaultInfo(comptime id: u64) Provider {
    return comptime .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = id } }} };
}

fn execDep(comptime label: []const u8, comptime path: []const u8) root.Dep {
    return comptime .{ .label = label, .providers = &.{ defaultInfo(3), .{ .name = provider_name, .fields = &.{.{ .key = "path", .value = .{ .string = path } }} } } };
}

fn withDeps(deps: []const root.Dep) Input {
    return .{ .deps = deps };
}

test "fromDeps finds the one executable the deps provide" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const source: root.Dep = .{ .label = "//a:src", .providers = &.{defaultInfo(4)} };
    const malformed: root.Dep = .{ .label = "//a:bad", .providers = &.{.{ .name = "ExecutableInfo", .fields = &.{.{ .key = "path", .value = .{ .integer = 1 } }} }} };
    try std.testing.expectEqualStrings("dist/0123456789ab_a", (try fromDeps(ctx, withDeps(&.{ execDep("//a:one", "dist/0123456789ab_a"), source, execDep("//a:two", "dist/0123456789ab_a") }))).path);
    try std.testing.expectError(error.RuleFailed, fromDeps(ctx, withDeps(&.{ execDep("//a:one", "dist/0123456789ab_a"), execDep("//b:two", "dist/0123456789ab_b") })));
    try std.testing.expectEqualStrings("deps provide different executables: 'dist/0123456789ab_a' and 'dist/0123456789ab_b'", ctx.message);
    try std.testing.expectError(error.RuleFailed, fromDeps(ctx, withDeps(&.{source})));
    try std.testing.expectEqualStrings("deps must include a target that provides ExecutableInfo (for example a bun_compile target)", ctx.message);
    try std.testing.expectError(error.RuleFailed, fromDeps(ctx, withDeps(&.{malformed})));
    try std.testing.expectEqualStrings("dep //a:bad has a malformed ExecutableInfo provider", ctx.message);
}

test "runStep runs the steps in the workspace and adds the executable's provider" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try runStep(ctx, .{ .src_artifact_ids = &.{5}, .srcs = &.{"s"} }, .{ .path = "dist/app" }, .{
        .steps = &.{.{ .script = .{ .lines = &.{"check \"$X\""}, .vars = &.{.{ .name = "X", .value = .{ .lit = "it's $a" } }} } }},
        .pass_through_env = &.{ "PATH", "HOME" },
        .toolchains = &.{"bun"},
    });
    try std.testing.expectEqualDeep(Output{
        .depsets = &.{.{ .direct = &.{5} }},
        .run_spec = .{
            .entrypoint = &.{ "/bin/sh", "-c", "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\nX='it'\\''s $a'\ncheck \"$X\"", "--" },
            .pass_through_env = &.{ "PATH", "HOME" },
            .toolchains = &.{"bun"},
        },
        .providers = &.{ defaultInfo(0), .{ .name = provider_name, .fields = &.{.{ .key = "path", .value = .{ .string = "dist/app" } }} } },
    }, out);
}
