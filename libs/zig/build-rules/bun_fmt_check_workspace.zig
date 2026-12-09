const std = @import("std");
const sr = @import("sindri_rule");
const Cmd = sr.cmd.Cmd;
const Arg = sr.cmd.Arg;

pub const declared_providers = .{ "DefaultInfo", "CheckInfo", "WorkspaceInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const paths = try sr.bun.pathsOrRoot(ctx, input);
    const ins = try ctx.arena.alloc(Arg, paths.len);
    for (paths, ins) |p, *a| a.* = .{ .in = p };
    const check = try (try (try (try Cmd.init("bun").arg(ctx, "fmt")).flag(ctx, "--check")).args(ctx, ins)).rest(ctx);
    return sr.bun.workspaceCheck(ctx, input, &.{.{ .run = check }});
}

const testing = sr.testing;

test "checks the root or the given paths in the workspace" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const cases = [_]struct { attrs: []const struct { []const u8, sr.Value }, script: []const u8 }{
        .{ .attrs = &.{}, .script = "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'fmt' '--check' '.' \"$@\"" },
        .{ .attrs = &.{.{ "paths", try t.strs(&.{ "apps", "libs/ts" }) }}, .script = "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'fmt' '--check' 'apps' 'libs/ts' \"$@\"" },
    };
    for (cases) |c| {
        const commands = try sr.bun.commandsOf(&t.ctx, try t.run(@This(), try t.withAttrs(.{}, c.attrs)));
        try std.testing.expectEqual(@as(?[]const []const u8, null), commands.action);
        try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", c.script, "--" }), commands.entrypoint);
    }
}

test "is a workspace check" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), .{});
    try std.testing.expectEqual(@as(usize, 3), out.providers.len);
    for ([_][]const u8{ "DefaultInfo", "CheckInfo", "WorkspaceInfo" }, out.providers) |name, p| try std.testing.expectEqualStrings(name, p.name);
}
