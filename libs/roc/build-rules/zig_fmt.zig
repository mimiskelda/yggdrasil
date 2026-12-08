const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "FixInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try sr.attr.checkMoved(ctx, input, "zig_fmt_check");
    return sr.target.asFix(ctx, try sr.toolchain.formatTarget(ctx, input, "zig", .write));
}

const src: sr.Input = .{ .srcs = &.{"a"}, .src_artifact_ids = &.{1} };

test "zig_fmt formats the srcs in the workspace" {
    var t = sr.testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), src);
    const spec = out.run_spec.?;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\nexec 'zig' 'fmt' 'a' \"$@\"", "--" }), spec.entrypoint);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"zig"}), spec.toolchains);
    try std.testing.expectEqualStrings("FixInfo", out.providers[1].name);
    try t.expectFailure(@This(), try t.withAttrs(src, &.{.{ "check", .{ .bool = true } }}), "attribute 'check' is gone: use the `zig_fmt_check` rule for the check");
}
