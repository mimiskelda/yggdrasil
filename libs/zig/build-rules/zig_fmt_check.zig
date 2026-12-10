const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try sr.attr.alwaysChecks(ctx, input, "zig_fmt_check");
    return sr.target.asCheck(ctx, try sr.toolchain.formatCheck(ctx, input, "zig"));
}

const src: sr.Input = .{ .srcs = &.{"a"}, .src_artifact_ids = &.{1} };

test "zig_fmt_check checks the srcs in a cached action" {
    var t = sr.testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), src);
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    try std.testing.expectEqualStrings("set -eu\n'zig' 'fmt' '--check' 'a'\nexec 'printf' '%s is formatted\\n' 'a'", out.actions[0].argv[2]);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"zig"}), out.actions[0].toolchains);
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);
    try t.expectFailure(@This(), try t.withAttrs(src, &.{.{ "check", .{ .bool = true } }}), "`zig_fmt_check` always checks; remove `check`");
}
