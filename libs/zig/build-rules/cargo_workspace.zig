const std = @import("std");
const sr = @import("sindri_rule");
const rust = sr.rust;

pub const declared_providers = .{ "DefaultInfo", "CargoWorkspaceInfo", "StoreInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return rust.workspaceOfTarget(ctx, input);
}

const testing = sr.testing;

const root_workspace: sr.Input = .{ .label = "//:cargo-workspace", .name = "cargo-workspace", .srcs = &.{ "Cargo.toml", "Cargo.lock", "rustfmt.toml" }, .src_artifact_ids = &.{ 1, 2, 3 } };

test "groups the workspace files and defines the rust plugin's store over its Cargo.lock" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), root_workspace);
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    try std.testing.expectEqualDeep(sr.StoreDef{ .plugin = "rust", .lockfiles = &.{"Cargo.lock"} }, out.store.?);
    try std.testing.expectEqualDeep(sr.store.StoreInfo{ .label = "//:cargo-workspace", .plugin = "rust" }, sr.store.decode(out.providers[2]).?);
}

test "two Cargo workspaces define two stores, and each consumer requests the one it depends on" {
    var t = testing.Fixture.init();
    defer t.deinit();
    var tools = root_workspace;
    tools.label = "//tools:cargo-workspace";
    tools.pkg = "tools";
    const root_out = try t.run(@This(), root_workspace);
    const tools_out = try t.run(@This(), tools);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"tools/Cargo.lock"}), tools_out.store.?.lockfiles);
    const root_dep: sr.Dep = .{ .label = root_workspace.label, .providers = root_out.providers };
    const tools_dep: sr.Dep = .{ .label = tools.label, .providers = tools_out.providers };
    try std.testing.expectEqualDeep(@as([]const sr.StoreRequest, &.{.{ .role = "cargo_crates", .label = "//:cargo-workspace" }}), try rust.stores(&t.ctx, .{ .deps = &.{root_dep} }));
    try std.testing.expectEqualDeep(@as([]const sr.StoreRequest, &.{.{ .role = "cargo_crates", .label = "//tools:cargo-workspace" }}), try rust.stores(&t.ctx, .{ .deps = &.{tools_dep} }));
    try std.testing.expectError(error.RuleFailed, rust.stores(&t.ctx, .{ .deps = &.{ root_dep, tools_dep } }));
}

test "fails without a Cargo.lock in srcs" {
    var t = testing.Fixture.init();
    defer t.deinit();
    var bare = root_workspace;
    bare.srcs = &.{"Cargo.toml"};
    bare.src_artifact_ids = &.{1};
    try t.expectFailure(@This(), bare, "attribute 'srcs' must name the Cargo workspace's Cargo.lock: cargo_workspace defines the rust plugin's crate store from it");
}
