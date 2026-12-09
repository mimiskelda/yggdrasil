const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{"DefaultInfo"};

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return sr.target.sourceGroup(ctx, input);
}

test "a source group exposes its srcs and the files of its deps" {
    var t = sr.testing.Fixture.init();
    defer t.deinit();
    const input: sr.Input = .{ .pkg = "libs/zig/kdl", .srcs = &.{"build.zig"}, .src_artifact_ids = &.{4}, .deps = &.{.{ .label = "//libs/zig/curl:lib", .providers = &.{.{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 7 } }} }} }} };
    const out = try t.run(@This(), input);
    try std.testing.expectEqualDeep(@as([]const sr.DepsetDecl, &.{.{ .direct = &.{4}, .transitive = &.{7} }}), out.depsets);
    try std.testing.expect(out.run_spec == null);
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
}
