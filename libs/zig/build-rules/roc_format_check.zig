const std = @import("std");
const sr = @import("sindri_rule");
const attr = sr.attr;
const target = sr.target;
const toolchain = sr.toolchain;

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try attr.alwaysChecks(ctx, input, "roc_format_check");
    return target.asCheck(ctx, try toolchain.formatTarget(ctx, input, "roc", .check));
}

const testing = sr.testing;

const one: sr.Input = .{ .srcs = &.{"a"}, .src_artifact_ids = &.{1} };

test "checks the srcs with roc fmt --check from the workspace root" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), one);
    const spec = out.run_spec.?;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\nexec 'roc' 'fmt' '--check' 'a' \"$@\"", "--" }), spec.entrypoint);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"roc"}), spec.toolchains);
    try std.testing.expectEqual(@as(usize, 2), out.providers.len);
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);
}

test "rejects the check attribute" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try t.withAttrs(one, &.{.{ "check", .{ .bool = true } }}), "`roc_format_check` always checks; remove `check`");
}
