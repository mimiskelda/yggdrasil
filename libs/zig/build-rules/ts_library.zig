const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "BunWorkspaceInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return sr.bun.forwardWorkspace(ctx, input, try sr.target.sourceGroup(ctx, input));
}

const testing = sr.testing;

test "groups the sources and the dependencies' files, and reaches no Bun workspace without one in its deps" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), .{
        .pkg = "libs/ts/result",
        .srcs = &.{"src/index.ts"},
        .src_artifact_ids = &.{3},
        .deps = &.{.{ .label = "//libs/ts/a:a", .providers = &.{.{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 5 } }} }} }},
    });
    try std.testing.expectEqualStrings(
        \\{"depsets":[{"direct":[3],"generated":[],"transitive":[5]}],"actions":[],"run_spec":null,"providers":[{"name":"DefaultInfo","fields":[{"key":"files","value":{"type":"depset","value":0}}]},{"name":"BunWorkspaceInfo","fields":[{"key":"store","value":{"type":"string","value":""}}]}],"externals":[]}
    , try t.encode(out));
}

test "forwards its deps' Bun workspace, so a target depending on the library installs from it" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const workspace: sr.Dep = .{ .label = "//:bun-workspace", .providers = &.{
        .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 1 } }} },
        .{ .name = "BunWorkspaceInfo", .fields = &.{.{ .key = "store", .value = .{ .string = "//:bun-workspace" } }} },
    } };
    const lib = try t.run(@This(), .{ .label = "//libs/ts/result:result", .pkg = "libs/ts/result", .deps = &.{workspace} });
    const consumer: sr.Input = .{ .pkg = "libs/ts/result", .deps = &.{.{ .label = "//libs/ts/result:result", .providers = lib.providers }} };
    try std.testing.expectEqualDeep(@as([]const sr.StoreRequest, &.{.{ .role = "bun_packages", .label = "//:bun-workspace" }}), try sr.bun.installStores(&t.ctx, consumer));
}

test "fails when its deps reach two Bun workspaces" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const a: sr.Dep = .{ .label = "//a:lib", .providers = &.{.{ .name = "BunWorkspaceInfo", .fields = &.{.{ .key = "store", .value = .{ .string = "//a:bun-workspace" } }} }} };
    const b: sr.Dep = .{ .label = "//b:lib", .providers = &.{.{ .name = "BunWorkspaceInfo", .fields = &.{.{ .key = "store", .value = .{ .string = "//b:bun-workspace" } }} }} };
    try t.expectFailure(@This(), .{ .deps = &.{ a, b } }, "deps reach two Bun workspaces: //a:bun-workspace and //b:bun-workspace");
}
