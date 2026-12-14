const std = @import("std");
const sr = @import("sindri_rule");
const go = sr.go;

pub const declared_providers = .{ "DefaultInfo", "GoPackageInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return sr.go_pkg.library(ctx, input);
}

const testing = sr.testing;

test "compiles the package into export data, a link archive and vet facts" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const ws = try sr.go_pkg.workspaceFixture(ctx, .{ .dir = "", .work = false, .store = "//:go-workspace" }, &.{});
    const out = try t.run(@This(), try sr.go_pkg.joinFixtures(ctx, .{ .pkg = "libs/go/greeting", .name = "greeting", .srcs = &.{"greeting.go"}, .src_artifact_ids = &.{4} }, &.{ws}));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "libs/go/greeting/greeting.x", "libs/go/greeting/greeting.a", "libs/go/greeting/greeting.vetx" }), out.actions[0].outputs);
    try std.testing.expectEqualStrings("GoPackageInfo", out.providers[1].name);
}

test "needs the workspace of its root, which must contain it" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try t.expectFailure(@This(), .{ .pkg = "a", .name = "a", .srcs = &.{"a.go"}, .src_artifact_ids = &.{4} }, "no dep provides GoWorkspaceInfo: add //<R>:go-workspace to this target's deps, where <R> is the directory of the go.work or go.mod of this package's Go workspace");
    const ws = try sr.go_pkg.workspaceFixture(ctx, .{ .dir = "libs/go", .work = false, .store = "" }, &.{});
    try t.expectFailure(@This(), try sr.go_pkg.joinFixtures(ctx, .{ .pkg = "apps/a", .name = "a", .srcs = &.{"a.go"}, .src_artifact_ids = &.{4} }, &.{ws}), "package 'apps/a' is outside the Go workspace at libs/go");
}
