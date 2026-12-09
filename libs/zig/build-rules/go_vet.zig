const std = @import("std");
const sr = @import("sindri_rule");
const go = sr.go;
const Step = sr.action.Step;

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const ws = try go.workspace(ctx, input);
    const pattern = try go.packagePattern(ctx, input, ws);
    const stamp = try sr.target.qualify(ctx, input, try ctx.print("{s}.stamp", .{input.name}));
    const steps = [_]Step{
        .{ .run = try (try go.goCmd(ctx, ws, "vet")).arg(ctx, pattern) },
        .{ .mkdir_parent = .{ .out = stamp } },
        .{ .script = .{ .lines = &.{"printf '%s is vetted\\n' \"$PATTERN\" | tee \"$STAMP\""}, .vars = &.{ .{ .name = "PATTERN", .value = .{ .lit = pattern } }, .{ .name = "STAMP", .value = .{ .out = stamp } } } } },
    };
    return sr.target.asCheck(ctx, try go.cachedAction(ctx, input, ws, &steps));
}

const testing = sr.testing;

test "vets the package in a cached action on any platform and stamps it" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const input: sr.Input = .{ .pkg = "apps/hello", .name = "vet", .srcs = &.{ "main.go", "main_test.go" }, .src_artifact_ids = &.{ 4, 5 }, .deps = try t.ctx.list(sr.Dep, &.{try go.workspaceDep(&t.ctx, "//apps/hello:go-workspace", .{ .dir = "apps/hello", .work = false, .store = "" })}) };
    const out = try t.run(@This(), input);
    const a = out.actions[0];
    try std.testing.expect(std.mem.indexOf(u8, a.argv[2], "\n(cd 'apps/hello' && 'go' 'vet' '.')\n") != null);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"apps/hello/vet.stamp"}), a.outputs);
    try std.testing.expectEqual(sr.Exec.any, a.exec);
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);
    var lone = input;
    lone.deps = &.{};
    try std.testing.expectError(error.RuleFailed, t.run(@This(), lone));
}
