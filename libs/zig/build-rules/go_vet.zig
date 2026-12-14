const std = @import("std");
const sr = @import("sindri_rule");
const go = sr.go;

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return sr.go_pkg.vetTarget(ctx, input);
}

const testing = sr.testing;

test "vets the package in a cached action on the target and stamps it" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const ws = try sr.go_pkg.workspaceFixture(ctx, .{ .dir = "apps/hello", .work = false, .store = "" }, &.{});
    const out = try t.run(@This(), try sr.go_pkg.joinFixtures(ctx, .{ .pkg = "apps/hello", .name = "vet", .srcs = &.{ "main.go", "main_test.go" }, .src_artifact_ids = &.{ 4, 5 } }, &.{ws}));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"apps/hello/vet.stamp"}), out.actions[0].outputs);
    try std.testing.expectEqual(sr.Exec.target, out.actions[0].exec);
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);
    try t.expectFailure(@This(), .{ .pkg = "apps/hello", .name = "vet", .srcs = &.{"main.go"}, .src_artifact_ids = &.{4} }, "no dep provides GoWorkspaceInfo: add //<R>:go-workspace to this target's deps, where <R> is the directory of the go.work or go.mod of this package's Go workspace");
}
