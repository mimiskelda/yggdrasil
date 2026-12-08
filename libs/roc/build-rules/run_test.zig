const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "TestInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const entrypoint = try sr.attr.stringList(ctx, input, "entrypoint");
    if (entrypoint.len == 0) return ctx.fail("attribute 'entrypoint' must not be empty", .{});
    const pass_through_env = try sr.attr.optionalStringList(ctx, input, "pass_through_env");
    return sr.target.asTest(ctx, try sr.target.runTarget(ctx, input, .{ .entrypoint = entrypoint, .pass_through_env = pass_through_env }));
}

const testing = sr.testing;

const script: sr.Input = .{ .srcs = &.{"s.sh"}, .src_artifact_ids = &.{9} };

test "a run_binary target that is a test" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try t.withAttrs(script, &.{.{ "entrypoint", try t.strs(&.{ "/bin/sh", "-c", "true" }) }}));
    const want = try sr.target.asTest(&t.ctx, try sr.target.runTarget(&t.ctx, script, .{ .entrypoint = &.{ "/bin/sh", "-c", "true" } }));
    try std.testing.expectEqualDeep(want, out);
    try t.expectFailure(@This(), script, "missing required attribute 'entrypoint'");
    try t.expectFailure(@This(), try t.withAttrs(script, &.{.{ "entrypoint", try t.strs(&.{}) }}), "attribute 'entrypoint' must not be empty");
}
