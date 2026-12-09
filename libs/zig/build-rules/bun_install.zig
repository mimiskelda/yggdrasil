const std = @import("std");
const sr = @import("sindri_rule");
const Cmd = sr.cmd.Cmd;

pub const declared_providers = .{ "DefaultInfo", "AllPackagesInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const install = try (try Cmd.init("bun").args(ctx, &.{
        .{ .toolchain_path = .{ .name = sr.bun.scripts_mount, .path = "workspace-lock.ts" } },
        .{ .lit = "bun" },
        .{ .lit = "install" },
        .{ .lit = "--frozen-lockfile" },
    })).rest(ctx);
    return sr.target.asAllPackages(ctx, try sr.bun.runTarget(ctx, input, .{ .steps = &.{ .stop_unless_args, .{ .run = install } } }));
}

const testing = sr.testing;

test "installs the workspace, then reinstalls with the extra arguments only when given" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), .{});
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\n[ \"$#\" -gt 0 ] || exit 0\nexec 'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' \"$@\"", "--" }), out.run_spec.?.entrypoint);
    try std.testing.expectEqualStrings("AllPackagesInfo", out.providers[1].name);
}
