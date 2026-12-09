const std = @import("std");
const sr = @import("sindri_rule");
const Cmd = sr.cmd.Cmd;
const Arg = sr.cmd.Arg;

pub const declared_providers = .{ "DefaultInfo", "FixInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try sr.attr.checkMoved(ctx, input, "bun_fmt_check");
    const paths = try sr.bun.pathsOrRoot(ctx, input);
    const ins = try ctx.arena.alloc(Arg, paths.len);
    for (paths, ins) |p, *a| a.* = .{ .in = p };
    const fmt = try (try (try Cmd.init("bun").arg(ctx, "fmt")).args(ctx, ins)).rest(ctx);
    return sr.target.asFix(ctx, try sr.bun.runTarget(ctx, input, .{ .steps = &.{.{ .run = fmt }} }));
}

const testing = sr.testing;

test "formats the root or the given paths in the workspace, ignoring hermetic" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const cases = [_]struct { attrs: []const struct { []const u8, sr.Value }, script: []const u8 }{
        .{ .attrs = &.{}, .script = "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'fmt' '.' \"$@\"" },
        .{ .attrs = &.{ .{ "paths", try t.strs(&.{ "apps", "libs" }) }, .{ "hermetic", .{ .bool = true } } }, .script = "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'fmt' 'apps' 'libs' \"$@\"" },
    };
    for (cases) |c| {
        const commands = try sr.bun.commandsOf(&t.ctx, try t.run(@This(), try t.withAttrs(.{}, c.attrs)));
        try std.testing.expectEqual(@as(?[]const []const u8, null), commands.action);
        try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", c.script, "--" }), commands.entrypoint);
    }
    try t.expectFailure(@This(), try t.withAttrs(.{}, &.{.{ "check", .{ .bool = false } }}), "attribute 'check' is gone: use the `bun_fmt_check` rule for the check");
}

test "is a fix" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), .{});
    try std.testing.expectEqual(@as(usize, 2), out.providers.len);
    try std.testing.expectEqualStrings("FixInfo", out.providers[1].name);
}
