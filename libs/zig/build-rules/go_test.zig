const std = @import("std");
const sr = @import("sindri_rule");
const go = sr.go;
const Step = sr.action.Step;

pub const declared_providers = .{ "DefaultInfo", "TestInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const ws = try go.workspace(ctx, input);
    const pattern = try go.packagePattern(ctx, input, ws);
    const log = try sr.target.qualify(ctx, input, try ctx.print("{s}.log", .{input.name}));
    const cmd = try (try go.goCmd(ctx, ws, "test")).args(ctx, &.{ .{ .lit = "-count=1" }, .{ .lit = pattern } });
    const lines = try ctx.list([]const u8, &.{
        "sindri_status=0",
        try ctx.print("{s} >\"$LOG\" 2>&1 || sindri_status=$?", .{try cmd.shellLine(ctx)}),
        "cat \"$LOG\"",
        "exit \"$sindri_status\"",
    });
    const steps = [_]Step{
        .{ .mkdir_parent = .{ .out = log } },
        .{ .script = .{ .lines = lines, .vars = &.{.{ .name = "LOG", .value = .{ .out = log } }} } },
    };
    const out = try go.cachedAction(ctx, input, ws, &steps);
    return sr.target.onTarget(ctx, try sr.target.asTest(ctx, out));
}

const testing = sr.testing;

fn testInput(t: *testing.Fixture, pkg: []const u8, ws: go.Workspace) !sr.Input {
    return .{ .pkg = pkg, .name = "test", .srcs = &.{ "greeting.go", "greeting_test.go" }, .src_artifact_ids = &.{ 4, 5 }, .deps = try t.ctx.list(sr.Dep, &.{try go.workspaceDep(&t.ctx, "//:go-workspace", ws)}) };
}

test "runs go test uncached by Go in one cached action on the target, keeping the log" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try testInput(&t, "libs/go/greeting", .{ .dir = "", .work = true, .store = "go_modules" }));
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    try std.testing.expect(std.mem.endsWith(u8, a.argv[2],
        \\LOG='libs/go/greeting/test.log'
        \\sindri_status=0
        \\'go' 'test' '-count=1' './libs/go/greeting' >"$LOG" 2>&1 || sindri_status=$?
        \\cat "$LOG"
        \\exit "$sindri_status"
    ));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"libs/go/greeting/test.log"}), a.outputs);
    try std.testing.expectEqual(sr.Exec.target, a.exec);
    try std.testing.expectEqual(sr.Exec.target, out.run_spec.?.exec);
    try std.testing.expectEqualStrings("TestInfo", out.providers[1].name);
}

test "the package at the workspace root is ." {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try testInput(&t, "libs/go", .{ .dir = "libs/go", .work = false, .store = "" }));
    try std.testing.expect(std.mem.indexOf(u8, out.actions[0].argv[2], "(cd 'libs/go' && 'go' 'test' '-count=1' '.')") != null);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"go"}), out.actions[0].toolchains);
}
