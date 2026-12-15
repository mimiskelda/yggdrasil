const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "TestInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    if (sr.attr.stringOr(input, "target", "").len != 0) return ctx.fail("zig_test runs the tests it builds, so it builds for the host only; build for another platform with zig_compile's 'target'", .{});
    const flags = try sr.attr.optionalStringList(ctx, input, "flags");
    const out = try sr.zig.target(ctx, input, .{ .step = "test", .archive = "", .install = .no_install, .flags = flags });
    return sr.target.onTarget(ctx, try sr.target.asTest(ctx, out));
}

const kdl: sr.Input = .{ .pkg = "libs/zig/kdl", .name = "test" };

test "zig_test runs zig build test in a cached action" {
    var t = sr.testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try t.run(@This(), kdl);
    const zig = sr.cmd.Cmd.init("zig").inDir("libs/zig/kdl");
    const zig_build = try zig.arg(ctx, "build");
    const steps = [_]sr.action.Step{
        .{ .scratch = &.{ "HOME", "ZIG_GLOBAL_CACHE_DIR" } },
        .{ .run = try zig_build.flag(ctx, "--fetch") },
        .{ .run = try zig_build.args(ctx, &.{ .{ .lit = "test" }, .{ .lit = "--summary" }, .{ .lit = "all" } }) },
    };
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    try std.testing.expectEqualDeep(try sr.action.render(ctx, &steps, .sandbox), out.actions[0].argv);
}

test "zig_test is a test whether hermetic or not, and runs on the target" {
    var t = sr.testing.Fixture.init();
    defer t.deinit();
    const hermetic = try t.run(@This(), kdl);
    try std.testing.expectEqual(@as(usize, 1), hermetic.actions.len);
    try std.testing.expect(sr.contains(&.{ hermetic.providers[0].name, hermetic.providers[1].name }, "TestInfo"));
    try std.testing.expectEqual(sr.Exec.target, hermetic.actions[0].exec);
    try std.testing.expectEqual(sr.Exec.target, hermetic.run_spec.?.exec);
    const workspace = try t.run(@This(), try t.withAttrs(kdl, &.{.{ "hermetic", .{ .bool = false } }}));
    try std.testing.expectEqual(@as(usize, 0), workspace.actions.len);
    try std.testing.expectEqualStrings("TestInfo", workspace.providers[1].name);
    try std.testing.expectEqual(sr.Exec.target, workspace.run_spec.?.exec);
}

test "zig_test refuses a target: its tests run where they are built" {
    var t = sr.testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try t.withAttrs(kdl, &.{.{ "target", sr.testing.str("aarch64-macos") }}), "zig_test runs the tests it builds, so it builds for the host only; build for another platform with zig_compile's 'target'");
}

test "zig_test passes flags to zig build test in the action and in the workspace run" {
    var t = sr.testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const flags = try t.strs(&.{ "-Dtest-filter=toolchain", "-Dtest-filter=Sandbox" });
    const filtered = [_]sr.cmd.Arg{ .{ .lit = "test" }, .{ .lit = "--summary" }, .{ .lit = "all" }, .{ .lit = "-Dtest-filter=toolchain" }, .{ .lit = "-Dtest-filter=Sandbox" } };
    const zig_build = try sr.cmd.Cmd.init("zig").inDir("libs/zig/kdl").arg(ctx, "build");
    const hermetic = try t.run(@This(), try t.withAttrs(kdl, &.{.{ "flags", flags }}));
    const steps = [_]sr.action.Step{
        .{ .scratch = &.{ "HOME", "ZIG_GLOBAL_CACHE_DIR" } },
        .{ .run = try zig_build.flag(ctx, "--fetch") },
        .{ .run = try zig_build.args(ctx, &filtered) },
    };
    try std.testing.expectEqualDeep(try sr.action.render(ctx, &steps, .sandbox), hermetic.actions[0].argv);
    const workspace = try t.run(@This(), try t.withAttrs(kdl, &.{ .{ "flags", flags }, .{ "hermetic", .{ .bool = false } } }));
    const run = [_]sr.action.Step{.{ .run = try (try zig_build.args(ctx, &filtered)).rest(ctx) }};
    try std.testing.expectEqualDeep(try sr.action.render(ctx, &run, .workspace), workspace.run_spec.?.entrypoint);
}
