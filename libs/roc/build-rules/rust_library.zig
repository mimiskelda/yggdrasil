const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{"DefaultInfo"};

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return sr.target.sourceGroup(ctx, input);
}

test "groups the crate's sources with the workspace files" {
    var t = sr.testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), .{ .pkg = "libs/rust/core", .name = "core", .src_artifact_ids = &.{4}, .deps = &.{.{ .label = "//:cargo-workspace", .providers = &.{.{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 9 } }} }} }} });
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    try std.testing.expectEqual(@as(?sr.RunSpec, null), out.run_spec);
    try std.testing.expectEqualDeep(@as([]const sr.DepsetDecl, &.{.{ .direct = &.{4}, .transitive = &.{9} }}), out.depsets);
    try std.testing.expectEqualDeep(@as([]const sr.Provider, &.{try sr.target.defaultInfo(&t.ctx, 0)}), out.providers);
}
