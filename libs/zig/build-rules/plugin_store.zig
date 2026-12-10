const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "StoreInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const plugin = try sr.attr.requiredString(ctx, input, "plugin");
    const defined = try sr.store.define(ctx, input, plugin, input.srcs);
    return sr.store.addDefinition(ctx, try sr.target.sourceGroup(ctx, input), defined);
}

const testing = sr.testing;

const fixture: sr.Input = .{
    .label = "//libs/zig/plugin-go:fixture-single-store",
    .pkg = "libs/zig/plugin-go",
    .name = "fixture-single-store",
    .srcs = &.{ "testdata/single/go.sum", "testdata/single/go.mod" },
    .src_artifact_ids = &.{ 4, 5 },
};

test "groups the lock files and defines the plugin's store over them, in srcs order" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try t.withAttrs(fixture, &.{.{ "plugin", testing.str("go") }}));
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    try std.testing.expectEqualStrings(
        \\{"depsets":[{"direct":[4,5],"generated":[],"transitive":[]}],"actions":[],"run_spec":null,"providers":[{"name":"DefaultInfo","fields":[{"key":"files","value":{"type":"depset","value":0}}]},{"name":"StoreInfo","fields":[{"key":"label","value":{"type":"string","value":"//libs/zig/plugin-go:fixture-single-store"}},{"key":"plugin","value":{"type":"string","value":"go"}}]}],"externals":[],"store":{"plugin":"go","lockfiles":["libs/zig/plugin-go/testdata/single/go.sum","libs/zig/plugin-go/testdata/single/go.mod"]}}
    , try t.encode(out));
}

test "a consumer can request the store it defines" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try t.withAttrs(fixture, &.{.{ "plugin", testing.str("go") }}));
    const consumer = try t.withAttrs(.{ .pkg = "libs/zig/plugin-go", .deps = &.{.{ .label = fixture.label, .providers = out.providers }} }, &.{.{ "stores", testing.str("go_fixture_single=:fixture-single-store") }});
    try std.testing.expectEqualDeep(@as([]const sr.StoreRequest, &.{.{ .role = "go_fixture_single", .label = fixture.label }}), try sr.store.requests(&t.ctx, consumer, "stores"));
}

test "needs a plugin name and at least one lock file" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), fixture, "missing required string attribute 'plugin'");
    try t.expectFailure(@This(), try t.withAttrs(fixture, &.{.{ "plugin", .{ .bool = true } }}), "attribute 'plugin' must be a string");
    try t.expectFailure(@This(), try t.withAttrs(fixture, &.{.{ "plugin", testing.str("") }}), "a store needs a plugin name");
    try t.expectFailure(@This(), try t.withAttrs(.{ .label = "//:store" }, &.{.{ "plugin", testing.str("go") }}), "a store needs at least one lock file among its srcs");
}
