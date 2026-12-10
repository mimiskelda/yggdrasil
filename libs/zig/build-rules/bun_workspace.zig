const std = @import("std");
const sr = @import("sindri_rule");
const bun = sr.bun;

pub const declared_providers = .{ "DefaultInfo", "BunWorkspaceInfo", "StoreInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return bun.workspaceOfTarget(ctx, input);
}

const testing = sr.testing;

const root_workspace: sr.Input = .{ .label = "//:bun-workspace", .pkg = "", .name = "bun-workspace", .srcs = &.{ "bun.lock", "bunfig.toml", "package.json" }, .src_artifact_ids = &.{ 1, 2, 3 } };

test "groups the workspace files, names itself in BunWorkspaceInfo and defines the typescript store over its bun.lock" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), root_workspace);
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    try std.testing.expectEqualStrings(
        \\{"depsets":[{"direct":[1,2,3],"generated":[],"transitive":[]}],"actions":[],"run_spec":null,"providers":[{"name":"DefaultInfo","fields":[{"key":"files","value":{"type":"depset","value":0}}]},{"name":"BunWorkspaceInfo","fields":[{"key":"store","value":{"type":"string","value":"//:bun-workspace"}}]},{"name":"StoreInfo","fields":[{"key":"label","value":{"type":"string","value":"//:bun-workspace"}},{"key":"plugin","value":{"type":"string","value":"typescript"}}]}],"externals":[],"store":{"plugin":"typescript","lockfiles":["bun.lock"]}}
    , try t.encode(out));
}

test "a nested workspace's store takes its own bun.lock, and its consumers request it as bun_packages" {
    var t = testing.Fixture.init();
    defer t.deinit();
    var nested = root_workspace;
    nested.label = "//apps/web:bun-workspace";
    nested.pkg = "apps/web";
    const out = try t.run(@This(), nested);
    try std.testing.expectEqualDeep(sr.StoreDef{ .plugin = "typescript", .lockfiles = &.{"apps/web/bun.lock"} }, out.store.?);
    const consumer: sr.Input = .{ .pkg = "apps/web", .deps = &.{.{ .label = nested.label, .providers = out.providers }} };
    try std.testing.expectEqualDeep(@as([]const sr.StoreRequest, &.{.{ .role = "bun_packages", .label = "//apps/web:bun-workspace" }}), try bun.installStores(&t.ctx, consumer));
}

test "needs bun.lock in its own package among its srcs" {
    var t = testing.Fixture.init();
    defer t.deinit();
    var no_lock = root_workspace;
    no_lock.srcs = &.{ "bunfig.toml", "package.json", "sub/bun.lock" };
    try t.expectFailure(@This(), no_lock, "bun_workspace needs bun.lock among its srcs");
}
