const std = @import("std");
const sr = @import("sindri_rule");
const go = sr.go;

pub const declared_providers = .{ "DefaultInfo", "GoWorkspaceInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const ws = try go.workspaceOfTarget(ctx, input);
    var out = try sr.target.sourceGroup(ctx, input);
    out.providers = try ctx.concat(sr.Provider, &.{ out.providers, &.{try go.workspaceProvider(ctx, ws)} });
    return out;
}

const testing = sr.testing;

const module: sr.Input = .{ .pkg = "libs/go", .name = "go-workspace", .srcs = &.{ "go.mod", "go.sum" }, .src_artifact_ids = &.{ 1, 2 } };

test "groups the lock files and names the workspace root, its mode and its store" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try t.withAttrs(module, &.{.{ "store", testing.str("go_modules") }}));
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    try std.testing.expectEqualStrings(
        \\{"depsets":[{"direct":[1,2],"generated":[],"transitive":[]}],"actions":[],"run_spec":null,"providers":[{"name":"DefaultInfo","fields":[{"key":"files","value":{"type":"depset","value":0}}]},{"name":"GoWorkspaceInfo","fields":[{"key":"dir","value":{"type":"string","value":"libs/go"}},{"key":"work","value":{"type":"boolean","value":false}},{"key":"store","value":{"type":"string","value":"go_modules"}}]}],"externals":[]}
    , try t.encode(out));
}

test "a go.work in the srcs makes it a workspace, and the store is optional" {
    var t = testing.Fixture.init();
    defer t.deinit();
    var work = module;
    work.pkg = "";
    work.srcs = &.{ "app/go.mod", "go.work", "go.work.sum" };
    const out = try t.run(@This(), work);
    try std.testing.expectEqualDeep(go.Workspace{ .dir = "", .work = true, .store = "" }, try go.workspace(&t.ctx, .{ .deps = &.{.{ .label = "//:go-workspace", .providers = out.providers }} }));
}

test "the store must be a store name" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try t.withAttrs(module, &.{.{ "store", .{ .bool = true } }}), "attribute 'store' must be a string");
    try t.expectFailure(@This(), try t.withAttrs(module, &.{.{ "store", testing.str("go-modules") }}), "attribute 'store' must name a WORKSPACE.kdl store (a lowercase letter, then [a-z0-9_]), got 'go-modules'");
    try t.expectFailure(@This(), try t.withAttrs(module, &.{.{ "store", testing.str("GoModules") }}), "attribute 'store' must name a WORKSPACE.kdl store (a lowercase letter, then [a-z0-9_]), got 'GoModules'");
    try t.expectFailure(@This(), try t.withAttrs(module, &.{.{ "store", testing.str("1go") }}), "attribute 'store' must name a WORKSPACE.kdl store (a lowercase letter, then [a-z0-9_]), got '1go'");
}
