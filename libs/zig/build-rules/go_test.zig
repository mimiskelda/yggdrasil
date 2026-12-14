const std = @import("std");
const sr = @import("sindri_rule");
const go = sr.go;

pub const declared_providers = .{ "DefaultInfo", "TestInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return sr.go_pkg.testTarget(ctx, input);
}

const testing = sr.testing;

test "builds the test binary in one action and runs it on the target in another" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const ws = try sr.go_pkg.workspaceFixture(ctx, .{ .dir = "", .work = true, .store = "//:go-workspace" }, &.{});
    const out = try t.run(@This(), try sr.go_pkg.joinFixtures(ctx, .{ .pkg = "libs/go/greeting", .name = "test", .srcs = &.{ "greeting.go", "greeting_test.go" }, .src_artifact_ids = &.{ 4, 5 } }, &.{ws}));
    try std.testing.expectEqual(@as(usize, 2), out.actions.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"libs/go/greeting/test.test"}), out.actions[0].outputs);
    try std.testing.expectEqual(sr.Exec.target, out.actions[1].exec);
    try std.testing.expectEqual(sr.Exec.target, out.run_spec.?.exec);
    try std.testing.expectEqualStrings("TestInfo", out.providers[1].name);
}
