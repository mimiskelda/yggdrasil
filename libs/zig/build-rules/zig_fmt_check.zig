const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try sr.attr.alwaysChecks(ctx, input, "zig_fmt_check");
    return sr.target.asCheck(ctx, try sr.toolchain.formatTarget(ctx, input, "zig", .check));
}

const src: sr.Input = .{ .srcs = &.{"a"}, .src_artifact_ids = &.{1} };

test "zig_fmt_check checks the srcs in the workspace" {
    var t = sr.testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), src);
    const spec = out.run_spec.?;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\nexec 'zig' 'fmt' '--check' 'a' \"$@\"", "--" }), spec.entrypoint);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"zig"}), spec.toolchains);
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);
    try t.expectFailure(@This(), try t.withAttrs(src, &.{.{ "check", .{ .bool = true } }}), "`zig_fmt_check` always checks; remove `check`");
}
