const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "FixInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try sr.attr.checkMoved(ctx, input, "release_config_check");
    return sr.target.asFix(ctx, try sr.bun.scriptTarget(ctx, input, try sr.attr.requiredString(ctx, input, "script"), &.{}));
}

const testing = sr.testing;

test "runs the script in the workspace with Bun and needs no install" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const listed = (try t.run(@This(), try t.withAttrs(.{}, &.{.{ "script", try t.strs(&.{"tools/rc.ts"}) }}))).run_spec.?;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\nexec 'bun' 'tools/rc.ts' \"$@\"", "--" }), listed.entrypoint);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"bun"}), listed.toolchains);
    const out = try t.run(@This(), try t.withAttrs(.{}, &.{.{ "script", testing.str("tools/rc.ts") }}));
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    try std.testing.expect(std.mem.indexOf(u8, out.run_spec.?.entrypoint[2], "install") == null);
    try std.testing.expectEqual(@as(usize, 2), out.providers.len);
    try std.testing.expectEqualStrings("FixInfo", out.providers[1].name);
}

test "the script is required and check moved to release_config_check" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), .{}, "missing required string attribute 'script'");
    try t.expectFailure(@This(), try t.withAttrs(.{}, &.{.{ "check", .{ .bool = true } }}), "attribute 'check' is gone: use the `release_config_check` rule for the check");
}
