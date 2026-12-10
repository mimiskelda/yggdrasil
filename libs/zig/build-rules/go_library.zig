const std = @import("std");
const sr = @import("sindri_rule");
const go = sr.go;

pub const declared_providers = .{"DefaultInfo"};

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    _ = try go.packagePattern(ctx, input, try go.workspace(ctx, input));
    return sr.target.sourceGroup(ctx, input);
}

const testing = sr.testing;

fn libInput(t: *testing.Fixture, pkg: []const u8) !sr.Input {
    return .{ .pkg = pkg, .name = "greeting", .srcs = &.{"greeting.go"}, .src_artifact_ids = &.{4}, .deps = try t.ctx.list(sr.Dep, &.{try go.workspaceDep(&t.ctx, "//:go-workspace", .{ .dir = "", .work = false, .store = "//:go-workspace" })}) };
}

test "groups the package's sources with the workspace files and the imported packages" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try libInput(&t, "libs/go/greeting"));
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    try std.testing.expectEqual(@as(?sr.RunSpec, null), out.run_spec);
    try std.testing.expectEqualDeep(@as([]const sr.DepsetDecl, &.{.{ .direct = &.{4}, .transitive = &.{9} }}), out.depsets);
    try std.testing.expectEqualDeep(@as([]const sr.Provider, &.{try sr.target.defaultInfo(&t.ctx, 0)}), out.providers);
}

test "needs the workspace of its root" {
    var t = testing.Fixture.init();
    defer t.deinit();
    var lone = try libInput(&t, "libs/go/greeting");
    lone.deps = &.{};
    try t.expectFailure(@This(), lone, "no dep provides GoWorkspaceInfo: add //<R>:go-workspace to this target's deps, where <R> is the directory of the go.work or go.mod of this package's Go workspace");
}
