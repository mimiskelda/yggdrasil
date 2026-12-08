const std = @import("std");
const sr = @import("sindri_rule");
const attr = sr.attr;
const target = sr.target;
const toolchain = sr.toolchain;

pub const declared_providers = .{ "DefaultInfo", "FixInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try attr.checkMoved(ctx, input, "roc_format_check");
    return target.asFix(ctx, try toolchain.formatTarget(ctx, input, "roc", .write));
}

const testing = sr.testing;

const one: sr.Input = .{ .srcs = &.{"a"}, .src_artifact_ids = &.{1} };

test "formats the srcs with roc fmt from the workspace root" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), one);
    const spec = out.run_spec.?;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\nexec 'roc' 'fmt' 'a' \"$@\"", "--" }), spec.entrypoint);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"roc"}), spec.toolchains);
    try std.testing.expectEqual(@as(usize, 2), out.providers.len);
    try std.testing.expectEqualStrings("FixInfo", out.providers[1].name);
}

test "rejects the retired check attribute" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try t.withAttrs(one, &.{.{ "check", .{ .bool = true } }}), "attribute 'check' is gone: use the `roc_format_check` rule for the check");
}
