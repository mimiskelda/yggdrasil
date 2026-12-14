const std = @import("std");
const sr = @import("sindri_rule");
const go = sr.go;

pub const declared_providers = .{ "DefaultInfo", "GoWorkspaceInfo", "StoreInfo", "GoToolsInfo", "GoThirdPartyInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return sr.go_pkg.workspaceOutput(ctx, input);
}

const testing = sr.testing;

const module: sr.Input = .{ .label = "//libs/go:go-workspace", .pkg = "libs/go", .name = "go-workspace", .srcs = &.{ "go.mod", "go.sum" }, .src_artifact_ids = &.{ 1, 2 } };

test "groups the lock files, names the workspace root and mode, defines the store over its go.sum and builds the builder, module info and standard library" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), module);
    try std.testing.expectEqual(@as(usize, 3), out.actions.len);
    try std.testing.expectEqualDeep(sr.StoreDef{ .plugin = "go", .lockfiles = &.{"libs/go/go.sum"} }, out.store.?);
    try std.testing.expectEqualDeep(go.Workspace{ .dir = "libs/go", .work = false, .store = "//libs/go:go-workspace" }, try go.workspace(&t.ctx, .{ .pkg = "libs/go", .deps = &.{.{ .label = module.label, .providers = out.providers }} }));
    for (out.actions) |a| try std.testing.expectEqual(@as(usize, 0), a.stores.len);
    try std.testing.expectEqualStrings("GoToolsInfo", out.providers[3].name);
    try std.testing.expectEqualStrings("GoThirdPartyInfo", out.providers[4].name);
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
