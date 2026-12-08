const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{"DefaultInfo"};

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const entrypoint = try sr.attr.stringList(ctx, input, "entrypoint");
    if (entrypoint.len == 0) return ctx.fail("attribute 'entrypoint' must not be empty", .{});
    const pass_through_env = try sr.attr.optionalStringList(ctx, input, "pass_through_env");
    return sr.target.runTarget(ctx, input, .{ .entrypoint = entrypoint, .pass_through_env = pass_through_env });
}

const testing = sr.testing;

const script: sr.Input = .{ .srcs = &.{"s.sh"}, .src_artifact_ids = &.{9} };

test "runs the entrypoint in the workspace with the srcs as inputs" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try t.withAttrs(script, &.{
        .{ "entrypoint", try t.strs(&.{ "/bin/sh", "-c", "echo hi" }) },
        .{ "pass_through_env", try t.strs(&.{ "PATH", "AWS_*" }) },
    }));
    try std.testing.expectEqualDeep(try sr.target.runTarget(&t.ctx, script, .{ .entrypoint = &.{ "/bin/sh", "-c", "echo hi" }, .pass_through_env = &.{ "PATH", "AWS_*" } }), out);
    const single = try t.run(@This(), try t.withAttrs(script, &.{.{ "entrypoint", testing.str("./tool") }}));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"./tool"}), single.run_spec.?.entrypoint);
}

test "the entrypoint is required and non-empty, pass_through_env a string list" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), script, "missing required attribute 'entrypoint'");
    try t.expectFailure(@This(), try t.withAttrs(script, &.{.{ "entrypoint", try t.strs(&.{}) }}), "attribute 'entrypoint' must not be empty");
    try t.expectFailure(@This(), try t.withAttrs(script, &.{.{ "entrypoint", try t.array(&.{ testing.str("a"), .{ .bool = true } }) }}), "attribute 'entrypoint' must be a string or a list of strings");
    try t.expectFailure(@This(), try t.withAttrs(script, &.{ .{ "entrypoint", testing.str("a") }, .{ "pass_through_env", testing.num("1") } }), "attribute 'pass_through_env' must be a string or a list of strings");
}
