const std = @import("std");
const sr = @import("sindri_rule");
const Cmd = sr.cmd.Cmd;
const Arg = sr.cmd.Arg;

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try sr.attr.alwaysChecks(ctx, input, "bun_fmt_check");
    try sr.attr.reject(ctx, input, "hermetic", "`bun_fmt_check` is always a cached action; use `bun_fmt_check_workspace` to check the workspace");
    const paths = try sr.bun.pathsOrRoot(ctx, input);
    return sr.target.asCheck(ctx, try sr.bun.cachedTarget(ctx, input, .{ .steps = &.{.{ .run = try fmtCheck(ctx, paths) }}, .install = false }));
}

fn fmtCheck(ctx: *sr.Context, paths: []const []const u8) sr.Error!Cmd {
    const ins = try ctx.arena.alloc(Arg, paths.len);
    for (paths, ins) |p, *a| a.* = .{ .in = p };
    return (try (try (try Cmd.init("bun").arg(ctx, "fmt")).flag(ctx, "--check")).args(ctx, ins)).rest(ctx);
}

const testing = sr.testing;

fn expected(ctx: *sr.Context, paths: []const []const u8) ![]const []const u8 {
    var check = try (try Cmd.init("bun").arg(ctx, "fmt")).flag(ctx, "--check");
    for (paths) |p| check = try check.input(ctx, p);
    const steps = try ctx.concat(sr.action.Step, &.{ try sr.bun.actionPrelude(ctx, false), &.{.{ .run = try check.rest(ctx) }} });
    return sr.action.render(ctx, steps, .sandbox);
}

test "checks the root or the given paths in a cached action and rejects hermetic and check" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const cases = [_]struct { attrs: []const struct { []const u8, sr.Value }, paths: []const []const u8 }{
        .{ .attrs = &.{}, .paths = &.{"."} },
        .{ .attrs = &.{.{ "paths", try t.strs(&.{ "apps", "libs" }) }}, .paths = &.{ "apps", "libs" } },
    };
    for (cases) |c| {
        const commands = try sr.bun.commandsOf(ctx, try t.run(@This(), try t.withAttrs(.{}, c.attrs)));
        try std.testing.expectEqualDeep(@as(?[]const []const u8, try expected(ctx, c.paths)), commands.action);
    }
    try t.expectFailure(@This(), try t.withAttrs(.{}, &.{.{ "hermetic", .{ .bool = false } }}), "`bun_fmt_check` is always a cached action; use `bun_fmt_check_workspace` to check the workspace");
    try t.expectFailure(@This(), try t.withAttrs(.{}, &.{.{ "check", .{ .bool = true } }}), "`bun_fmt_check` always checks; remove `check`");
}

test "needs only Bun, skips the install and is a check" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), .{});
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const act = out.actions[0];
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"bun"}), act.toolchains);
    try std.testing.expectEqualStrings("/bin/sh", act.argv[0]);
    try std.testing.expectEqualStrings("-c", act.argv[1]);
    try std.testing.expect(std.mem.indexOf(u8, act.argv[2], "bun install") == null);
    try std.testing.expectEqual(@as(usize, 2), out.providers.len);
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);
}
