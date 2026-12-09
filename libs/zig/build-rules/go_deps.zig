const std = @import("std");
const sr = @import("sindri_rule");
const go = sr.go;

pub const declared_providers = .{ "DefaultInfo", "FixInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const ws = try go.workspace(ctx, input);
    const steps = try go.generatorSteps(ctx, ws, .write, try go.platforms(ctx, input));
    return sr.target.asFix(ctx, try go.cachedActionCopied(ctx, input, ws, steps));
}

const testing = sr.testing;

fn depsInput(t: *testing.Fixture, ws: go.Workspace, attrs: []const struct { []const u8, sr.Value }) !sr.Input {
    return t.withAttrs(.{ .pkg = ws.dir, .name = "go-deps", .srcs = &.{ "main.go", "greeting/greeting.go" }, .src_artifact_ids = &.{ 1, 2 }, .deps = try t.ctx.list(sr.Dep, &.{try go.workspaceDep(&t.ctx, "//libs/go:go-workspace", ws)}) }, attrs);
}

test "writes the map in a cached action over the workspace's sources and copies it to the workspace root" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ws: go.Workspace = .{ .dir = "libs/go", .work = true, .store = "go_modules" };
    const out = try t.run(@This(), try depsInput(&t, ws, &.{.{ "platforms", try t.strs(&.{ "linux/amd64", "darwin/arm64" }) }}));
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "go", "go_modules" }), a.toolchains);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"libs/go/sindri-go-deps.json"}), a.outputs);
    const script = a.argv[2];
    try std.testing.expect(std.mem.startsWith(u8, script, "set -eu\nexport TMPDIR=/tmp HOME=\"$PWD/.sindri-home\" GO_TMP=\"$PWD/.sindri-go-tmp\"\n"));
    try std.testing.expect(std.mem.indexOf(u8, script, "\nexport GOWORK=\"$PWD/$GOWORK\"\nmkdir -p \"$GO_TMP/gen\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, sr.go.generator_source[0..200]) != null);
    try std.testing.expect(std.mem.endsWith(u8, script, "\n(cd 'libs/go' && 'sindri_go_deps' '-write' 'sindri-go-deps.json' '-platforms' 'linux/amd64,darwin/arm64')"));
    try std.testing.expectEqual(sr.Exec.any, a.exec);
    try std.testing.expectEqualDeep(@as([]const sr.DepsetDecl, &.{ .{ .direct = &.{ 1, 2 }, .transitive = &.{9} }, .{ .generated = &.{"libs/go/sindri-go-deps.json"} } }), out.depsets);
    const spec = out.run_spec.?;
    try std.testing.expectEqual(@as(u64, 1), spec.input_depset);
    try std.testing.expectEqualStrings(
        \\set -eu
        \\SINDRI_OUTPUTS="$PWD"
        \\cd "$SINDRI_WORKSPACE_ROOT"
        \\mkdir -p "$(dirname 'libs/go/sindri-go-deps.json')"
        \\rm -f 'libs/go/sindri-go-deps.json'
        \\cp "$SINDRI_OUTPUTS"/'libs/go/sindri-go-deps.json' 'libs/go/sindri-go-deps.json'
    , spec.entrypoint[2]);
    try std.testing.expectEqual(sr.Exec.any, spec.exec);
    try std.testing.expectEqualStrings("FixInfo", out.providers[1].name);
}

test "defaults to the five platforms and needs the workspace" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try depsInput(&t, .{ .dir = "", .work = false, .store = "" }, &.{}));
    try std.testing.expect(std.mem.endsWith(u8, out.actions[0].argv[2], "\n'sindri_go_deps' '-write' 'sindri-go-deps.json' '-platforms' 'darwin/amd64,darwin/arm64,linux/amd64,linux/arm64,windows/amd64'"));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"sindri-go-deps.json"}), out.actions[0].outputs);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"go"}), out.actions[0].toolchains);
    try t.expectFailure(@This(), try depsInput(&t, .{ .dir = "", .work = false, .store = "" }, &.{.{ "platforms", testing.str("linux") }}), "attribute 'platforms': 'linux' is not GOOS/GOARCH");
    try std.testing.expectError(error.RuleFailed, t.run(@This(), .{ .name = "go-deps" }));
}
