const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "CheckInfo", "WorkspaceInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try sr.attr.alwaysChecks(ctx, input, "release_config_check");
    return sr.target.asWorkspace(ctx, try sr.target.asCheck(ctx, try sr.bun.scriptTarget(ctx, input, try sr.attr.requiredString(ctx, input, "script"), &.{"--check"})));
}

const testing = sr.testing;

test "runs the script with --check as a workspace check" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try t.withAttrs(.{}, &.{.{ "script", testing.str("tools/rc.ts") }}));
    const spec = out.run_spec.?;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\nexec 'bun' 'tools/rc.ts' '--check' \"$@\"", "--" }), spec.entrypoint);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"bun"}), spec.toolchains);
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    try std.testing.expectEqual(@as(usize, 3), out.providers.len);
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);
    try std.testing.expectEqualStrings("WorkspaceInfo", out.providers[2].name);
}

test "the script is required and check is not an option" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), .{}, "missing required string attribute 'script'");
    try t.expectFailure(@This(), try t.withAttrs(.{}, &.{.{ "check", .{ .bool = true } }}), "`release_config_check` always checks; remove `check`");
}
