const std = @import("std");
const sr = @import("sindri_rule");
const Cmd = sr.cmd.Cmd;
const Arg = sr.cmd.Arg;

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try sr.attr.reject(ctx, input, "hermetic", "`bun_lint` is always a cached action; use `bun_lint_workspace` to lint the workspace");
    const paths = try sr.bun.pathsOrRoot(ctx, input);
    return sr.target.asCheck(ctx, try sr.bun.cachedTarget(ctx, input, .{ .steps = &.{.{ .run = try lint(ctx, paths) }}, .install = false }));
}

fn lint(ctx: *sr.Context, paths: []const []const u8) sr.Error!Cmd {
    const ins = try ctx.arena.alloc(Arg, paths.len);
    for (paths, ins) |p, *a| a.* = .{ .in = p };
    return (try (try Cmd.init("bun").arg(ctx, "lint")).args(ctx, ins)).rest(ctx);
}

const testing = sr.testing;

fn expected(ctx: *sr.Context, paths: []const []const u8) ![]const []const u8 {
    var cmd = try Cmd.init("bun").arg(ctx, "lint");
    for (paths) |p| cmd = try cmd.input(ctx, p);
    const steps = try ctx.concat(sr.action.Step, &.{ try sr.bun.actionPrelude(ctx, false), &.{.{ .run = try cmd.rest(ctx) }} });
    return sr.action.render(ctx, steps, .sandbox);
}

test "lints the root or the given paths in a cached action and rejects hermetic and malformed paths" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const cases = [_]struct { attrs: []const struct { []const u8, sr.Value }, paths: []const []const u8 }{
        .{ .attrs = &.{}, .paths = &.{"."} },
        .{ .attrs = &.{.{ "paths", try t.strs(&.{ "apps/regent", "libs/ts" }) }}, .paths = &.{ "apps/regent", "libs/ts" } },
    };
    for (cases) |c| {
        const commands = try sr.bun.commandsOf(ctx, try t.run(@This(), try t.withAttrs(.{}, c.attrs)));
        try std.testing.expectEqualDeep(@as(?[]const []const u8, try expected(ctx, c.paths)), commands.action);
    }
    try t.expectFailure(@This(), try t.withAttrs(.{}, &.{.{ "hermetic", .{ .bool = false } }}), "`bun_lint` is always a cached action; use `bun_lint_workspace` to lint the workspace");
    try t.expectFailure(@This(), try t.withAttrs(.{}, &.{.{ "paths", testing.num("1") }}), "attribute 'paths' must be a string or a list of strings");
}

test "needs only Bun, skips the install and execs the lint" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), .{});
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const act = out.actions[0];
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"bun"}), act.toolchains);
    try std.testing.expectEqualStrings("/bin/sh", act.argv[0]);
    try std.testing.expectEqualStrings("-c", act.argv[1]);
    try std.testing.expect(std.mem.indexOf(u8, act.argv[2], "bun install") == null);
    try std.testing.expect(std.mem.endsWith(u8, act.argv[2], "\nexec 'bun' 'lint' '.' \"$@\""));
}

test "is a check" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), .{});
    try std.testing.expectEqual(@as(usize, 2), out.providers.len);
    for ([_][]const u8{ "DefaultInfo", "CheckInfo" }, out.providers) |name, p| try std.testing.expectEqualStrings(name, p.name);
}
