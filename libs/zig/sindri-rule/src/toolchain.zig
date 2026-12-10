const std = @import("std");
const root = @import("root.zig");
const action = @import("action.zig");
const cmd_mod = @import("cmd.zig");
const target = @import("target.zig");
const Context = root.Context;
const Error = root.Error;
const Input = root.Input;
const Output = root.Output;
const Cmd = cmd_mod.Cmd;
const Arg = cmd_mod.Arg;

pub const Mode = enum { write, check };

pub const pass_through_env = [_][]const u8{ "PATH", "HOME", "TMPDIR", "TERM", "NO_COLOR", "XDG_CACHE_HOME", "SINDRI_*", "ZIG_*" };

pub fn isName(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isLower(s[0])) return false;
    for (s[1..]) |b| if (!(std.ascii.isLower(b) or std.ascii.isDigit(b) or b == '_')) return false;
    return true;
}

pub fn runTarget(ctx: *Context, input: Input, tool: []const u8, steps: []const action.Step) Error!Output {
    return targetOf(ctx, input, tool, try action.render(ctx, steps, .workspace));
}

pub fn srcArgs(ctx: *Context, input: Input) Error![]const []const u8 {
    if (input.srcs.len == 0) return ctx.fail("attribute 'srcs' must name at least one file", .{});
    return target.srcExecPaths(ctx, input);
}

pub fn formatCmd(ctx: *Context, input: Input, tool: []const u8, mode: Mode) Error!Cmd {
    const srcs = try srcArgs(ctx, input);
    var cmd = try Cmd.init(tool).arg(ctx, "fmt");
    if (mode == .check) cmd = try cmd.arg(ctx, "--check");
    const ins = try ctx.arena.alloc(Arg, srcs.len);
    for (srcs, ins) |p, *a| a.* = .{ .in = p };
    return (try cmd.args(ctx, ins)).rest(ctx);
}

pub fn formatTarget(ctx: *Context, input: Input, tool: []const u8, mode: Mode) Error!Output {
    const cmd = try formatCmd(ctx, input, tool, mode);
    return runTarget(ctx, input, tool, &.{.{ .run = cmd }});
}

pub fn formatCheck(ctx: *Context, input: Input, tool: []const u8) Error!Output {
    const srcs = try srcArgs(ctx, input);
    const files = try ctx.arena.alloc(Arg, srcs.len);
    for (srcs, files) |p, *f| f.* = .{ .in = p };
    const check = try (try (try Cmd.init(tool).arg(ctx, "fmt")).arg(ctx, "--check")).args(ctx, files);
    const report = try (try Cmd.init("printf").arg(ctx, "%s is formatted\\n")).args(ctx, files);
    var a = try action.Action.init(0).steps(ctx, &.{ .{ .run = check }, .{ .run = report } });
    a = try a.toolchains(ctx, &.{tool});
    return .{
        .depsets = try ctx.list(root.DepsetDecl, &.{ try target.inputsDepset(ctx, input), .{} }),
        .actions = try ctx.list(root.Action, &.{try a.build(ctx)}),
        .run_spec = .{
            .entrypoint = try action.render(ctx, &.{}, .workspace),
            .pass_through_env = &.{ "PATH", "HOME", "TMPDIR" },
            .input_depset = 1,
        },
        .providers = try ctx.list(root.Provider, &.{try target.defaultInfo(ctx, 1)}),
    };
}

fn targetOf(ctx: *Context, input: Input, tool: []const u8, entrypoint: []const []const u8) Error!Output {
    return target.runTarget(ctx, input, .{
        .entrypoint = entrypoint,
        .pass_through_env = &pass_through_env,
        .toolchains = try ctx.list([]const u8, &.{tool}),
    });
}

const testing = @import("testing.zig");

const pkg: Input = .{ .pkg = "libs/zig/kdl", .srcs = &.{ "build.zig", "src/root.zig" }, .src_artifact_ids = &.{ 1, 2 } };

test "isName takes a lowercase letter, then lowercase letters, digits and '_', as WORKSPACE.kdl does" {
    for ([_][]const u8{ "go", "go_modules", "zig2", "a_b_1" }) |ok| try std.testing.expect(isName(ok));
    for ([_][]const u8{ "", "Go", "go-modules", "1go", "_go", "goModules", "go.mod" }) |bad| try std.testing.expect(!isName(bad));
}

test "formatCmd formats the srcs and passes extra arguments through" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "zig", "fmt", "libs/zig/kdl/build.zig", "libs/zig/kdl/src/root.zig", "$@" }), try (try formatCmd(ctx, pkg, "zig", .write)).render(ctx));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "roc", "fmt", "--check", "libs/zig/kdl/build.zig", "libs/zig/kdl/src/root.zig", "$@" }), try (try formatCmd(ctx, pkg, "roc", .check)).render(ctx));
    try std.testing.expectError(error.RuleFailed, formatCmd(ctx, .{}, "zig", .check));
    try std.testing.expectEqualStrings("attribute 'srcs' must name at least one file", ctx.message);
}

test "formatTarget runs the format command from the workspace root" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const spec = (try formatTarget(ctx, pkg, "roc", .check)).run_spec.?;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\nexec 'roc' 'fmt' '--check' 'libs/zig/kdl/build.zig' 'libs/zig/kdl/src/root.zig' \"$@\"", "--" }), spec.entrypoint);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"roc"}), spec.toolchains);
    try std.testing.expectEqual(@as(u64, 0), spec.input_depset);
    try std.testing.expectError(error.RuleFailed, formatTarget(ctx, .{}, "zig", .check));
    try std.testing.expectEqualStrings("attribute 'srcs' must name at least one file", ctx.message);
}

test "formatCheck checks the srcs in a cached action that writes nothing" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try formatCheck(ctx, pkg, "zig");
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    try std.testing.expectEqualStrings(
        \\set -eu
        \\'zig' 'fmt' '--check' 'libs/zig/kdl/build.zig' 'libs/zig/kdl/src/root.zig'
        \\exec 'printf' '%s is formatted\n' 'libs/zig/kdl/build.zig' 'libs/zig/kdl/src/root.zig'
    , a.argv[2]);
    try std.testing.expectEqual(@as(usize, 0), a.outputs.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"zig"}), a.toolchains);
    try std.testing.expectEqualDeep(@as([]const root.DepsetDecl, &.{ .{ .direct = &.{ 1, 2 } }, .{} }), out.depsets);
    try std.testing.expectEqual(@as(u64, 1), out.run_spec.?.input_depset);
    try std.testing.expectError(error.RuleFailed, formatCheck(ctx, .{}, "zig"));
    try std.testing.expectEqualStrings("attribute 'srcs' must name at least one file", ctx.message);
}

test "runTarget runs a plain command directly with the tool's toolchain" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try runTarget(ctx, .{ .srcs = &.{"a.zig"}, .src_artifact_ids = &.{3} }, "zig", &.{.{ .run = try Cmd.init("zig").rest(ctx) }});
    try std.testing.expectEqualDeep(@as([]const root.DepsetDecl, &.{.{ .direct = &.{3} }}), out.depsets);
    const spec = out.run_spec.?;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"zig"}), spec.entrypoint);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"zig"}), spec.toolchains);
    try std.testing.expect(root.contains(spec.pass_through_env, "SINDRI_*"));
    try std.testing.expect(root.contains(spec.pass_through_env, "ZIG_*"));
}
