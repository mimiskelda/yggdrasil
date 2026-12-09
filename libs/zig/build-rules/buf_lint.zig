const std = @import("std");
const sr = @import("sindri_rule");
const Cmd = sr.cmd.Cmd;

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const lint = try (try Cmd.init("buf").arg(ctx, "lint")).rest(ctx);
    return sr.target.asCheck(ctx, try sr.buf.cachedTarget(ctx, input, &.{.{ .run = lint }}));
}

const testing = sr.testing;

test "runs buf lint in a cached action and as a check" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), .{ .pkg = "proto", .name = "lint" });
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const argv = out.actions[0].argv;
    try std.testing.expectEqual(@as(usize, 4), argv.len);
    try std.testing.expectEqualStrings("/bin/sh", argv[0]);
    try std.testing.expectEqualStrings("-c", argv[1]);
    try std.testing.expect(std.mem.endsWith(u8, argv[2], "\nexec 'buf' 'lint' \"$@\""));
    try std.testing.expectEqualStrings("--", argv[3]);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"buf"}), out.actions[0].toolchains);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"buf"}), out.run_spec.?.toolchains);
    try std.testing.expectEqual(@as(usize, 2), out.providers.len);
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);
}
