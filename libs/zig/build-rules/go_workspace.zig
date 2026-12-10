const std = @import("std");
const sr = @import("sindri_rule");
const go = sr.go;

pub const declared_providers = .{ "DefaultInfo", "GoWorkspaceInfo", "StoreInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return go.workspaceOfTarget(ctx, input);
}

const testing = sr.testing;

const module: sr.Input = .{ .label = "//libs/go:go-workspace", .pkg = "libs/go", .name = "go-workspace", .srcs = &.{ "go.mod", "go.sum" }, .src_artifact_ids = &.{ 1, 2 } };

test "groups the lock files, names the workspace root and mode, and defines the store over its go.sum" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), module);
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    try std.testing.expectEqualStrings(
        \\{"depsets":[{"direct":[1,2],"generated":[],"transitive":[]}],"actions":[],"run_spec":null,"providers":[{"name":"DefaultInfo","fields":[{"key":"files","value":{"type":"depset","value":0}}]},{"name":"GoWorkspaceInfo","fields":[{"key":"dir","value":{"type":"string","value":"libs/go"}},{"key":"work","value":{"type":"boolean","value":false}},{"key":"store","value":{"type":"string","value":"//libs/go:go-workspace"}}]},{"name":"StoreInfo","fields":[{"key":"label","value":{"type":"string","value":"//libs/go:go-workspace"}},{"key":"plugin","value":{"type":"string","value":"go"}}]}],"externals":[],"store":{"plugin":"go","lockfiles":["libs/go/go.sum"]}}
    , try t.encode(out));
}

test "a go.work makes it a workspace whose store takes every go.sum and go.work.sum in srcs order" {
    var t = testing.Fixture.init();
    defer t.deinit();
    var work = module;
    work.label = "//:go-workspace";
    work.pkg = "";
    work.srcs = &.{ "app/go.mod", "app/go.sum", "go.work", "go.work.sum", "greet/go.mod", "greet/go.sum", "notgo.sum" };
    work.src_artifact_ids = &.{ 1, 2, 3, 4, 5, 6, 7 };
    const out = try t.run(@This(), work);
    try std.testing.expectEqualDeep(sr.StoreDef{ .plugin = "go", .lockfiles = &.{ "app/go.sum", "go.work.sum", "greet/go.sum" } }, out.store.?);
    const ws = try go.workspace(&t.ctx, .{ .deps = &.{.{ .label = work.label, .providers = out.providers }} });
    try std.testing.expectEqualDeep(go.Workspace{ .dir = "", .work = true, .store = "//:go-workspace" }, ws);
    const consumer: sr.Input = .{ .pkg = "app", .deps = &.{.{ .label = work.label, .providers = out.providers }} };
    try std.testing.expectEqualDeep(@as([]const sr.StoreRequest, &.{.{ .role = "go_modules", .label = "//:go-workspace" }}), try go.stores(&t.ctx, try go.workspace(&t.ctx, consumer)));
}

test "a workspace with no go.sum defines no store but still names itself in StoreInfo" {
    var t = testing.Fixture.init();
    defer t.deinit();
    var bare = module;
    bare.srcs = &.{"go.mod"};
    bare.src_artifact_ids = &.{1};
    const out = try t.run(@This(), bare);
    try std.testing.expectEqual(@as(?sr.StoreDef, null), out.store);
    try std.testing.expectEqualDeep(sr.store.StoreInfo{ .label = "//libs/go:go-workspace", .plugin = "go" }, sr.store.decode(out.providers[2]).?);
    const ws = try go.workspace(&t.ctx, .{ .deps = &.{.{ .label = module.label, .providers = out.providers }} });
    try std.testing.expectEqualStrings("", ws.store);
    try std.testing.expectEqual(@as(usize, 0), (try go.stores(&t.ctx, ws)).len);
}

test "the store attribute is gone" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try t.withAttrs(module, &.{.{ "store", testing.str("go_modules") }}), "attribute 'store' was removed: go_workspace defines its store from its go.sum and go.work.sum srcs");
}
