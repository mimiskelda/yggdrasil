const std = @import("std");
const sr = @import("sindri_rule");
const go = sr.go;

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try sr.attr.alwaysChecks(ctx, input, "go_deps_check");
    const ws = try go.workspace(ctx, input);
    const steps = try go.generatorSteps(ctx, ws, .check, try go.platforms(ctx, input));
    return sr.target.asCheck(ctx, try go.cachedAction(ctx, input, ws, steps));
}

const testing = sr.testing;

fn checkInput(t: *testing.Fixture, ws: go.Workspace) !sr.Input {
    return .{ .pkg = ws.dir, .name = "go-deps-check", .srcs = &.{ "sindri-go-deps.json", "main.go", "greeting/greeting.go" }, .src_artifact_ids = &.{ 1, 2, 3 }, .deps = try t.ctx.list(sr.Dep, &.{try go.workspaceDep(&t.ctx, "//apps/hello:go-workspace", ws)}) };
}

test "regenerates the map in a cached action and names the fix when it is stale" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try checkInput(&t, .{ .dir = "apps/hello", .work = false, .store = "go_modules" }));
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    try std.testing.expect(std.mem.endsWith(u8, a.argv[2],
        \\MAP='apps/hello/sindri-go-deps.json'
        \\FIX='//apps/hello:go-deps'
        \\sindri_status=0
        \\(cd 'apps/hello' && 'sindri_go_deps' '-check' 'sindri-go-deps.json' '-platforms' 'darwin/amd64,darwin/arm64,linux/amd64,linux/arm64,windows/amd64') || sindri_status=$?
        \\if [ "$sindri_status" -eq 3 ]; then printf '%s is stale; run ./sindri run %s and commit it\n' "$MAP" "$FIX" >&2; fi
        \\exit "$sindri_status"
    ));
    try std.testing.expect(std.mem.startsWith(u8, a.argv[2], "set -eu\nexport TMPDIR=/tmp HOME=\"$PWD/.sindri-home\" GO_TMP=\"$PWD/.sindri-go-tmp\"\n"));
    try std.testing.expectEqual(@as(usize, 0), a.outputs.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "go", "go_modules" }), a.toolchains);
    try std.testing.expectEqual(sr.Exec.any, a.exec);
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);
}

test "needs the workspace and always checks" {
    var t = testing.Fixture.init();
    defer t.deinit();
    var lone = try checkInput(&t, .{ .dir = "", .work = false, .store = "" });
    lone.deps = &.{};
    try std.testing.expectError(error.RuleFailed, t.run(@This(), lone));
    try t.expectFailure(@This(), try t.withAttrs(lone, &.{.{ "check", .{ .bool = true } }}), "`go_deps_check` always checks; remove `check`");
}
