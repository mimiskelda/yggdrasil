const std = @import("std");
const sr = @import("sindri_rule");
const go = sr.go;
const Arg = sr.cmd.Arg;
const Step = sr.action.Step;
const ScriptVar = sr.action.ScriptVar;

pub const declared_providers = .{ "DefaultInfo", "ExecutableInfo" };

const Platform = struct { goos: []const u8, goarch: []const u8 };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const ws = try go.workspace(ctx, input);
    const pattern = try go.packagePattern(ctx, input, ws);
    const platform = try crossPlatform(ctx, input);
    const out_path = sr.attr.stringOr(input, "output_path", try defaultOutput(ctx, input));
    if (out_path.len == 0) return ctx.fail("attribute 'output_path' must not be empty", .{});
    const build = try (try go.goCmd(ctx, ws, "build")).args(ctx, &.{ .{ .lit = "-trimpath" }, Arg.optOf("-o", .{ .out = out_path }), .{ .lit = pattern } });
    const cross: []const Step = if (platform) |p| try ctx.list(Step, &.{.{ .script = .{
        .lines = &.{"export GOOS GOARCH"},
        .vars = try ctx.list(ScriptVar, &.{ .{ .name = "GOOS", .value = .{ .lit = p.goos } }, .{ .name = "GOARCH", .value = .{ .lit = p.goarch } } }),
    } }}) else &.{};
    const steps = try ctx.concat(Step, &.{ cross, &.{ .{ .mkdir_parent = .{ .out = out_path } }, .{ .run = build } } });
    const out = try go.cachedActionCopied(ctx, input, ws, steps);
    return sr.exec.addProvider(ctx, try sr.target.onTargetIf(ctx, out, platform == null), .{ .path = out_path });
}

fn defaultOutput(ctx: *sr.Context, input: sr.Input) sr.Error![]const u8 {
    if (input.pkg.len == 0) return ctx.print("dist/{s}", .{input.name});
    return ctx.print("dist/{s}/{s}", .{ input.pkg, input.name });
}

fn crossPlatform(ctx: *sr.Context, input: sr.Input) sr.Error!?Platform {
    const has_os = sr.attr.has(input, "goos");
    const has_arch = sr.attr.has(input, "goarch");
    if (!has_os and !has_arch) return null;
    if (has_os != has_arch) return ctx.fail("attributes 'goos' and 'goarch' go together: set both or neither", .{});
    const goos = sr.attr.string(input, "goos") orelse return ctx.fail("attribute 'goos' must be a string", .{});
    const goarch = sr.attr.string(input, "goarch") orelse return ctx.fail("attribute 'goarch' must be a string", .{});
    if (goos.len == 0 or goarch.len == 0) return ctx.fail("attributes 'goos' and 'goarch' must not be empty", .{});
    return .{ .goos = goos, .goarch = goarch };
}

const testing = sr.testing;

fn binInput(t: *testing.Fixture, attrs: []const struct { []const u8, sr.Value }) !sr.Input {
    const ws: go.Workspace = .{ .dir = "libs/go", .work = false, .store = "//libs/go:go-workspace" };
    return t.withAttrs(.{ .pkg = "libs/go/cmd/hello", .name = "hello", .srcs = &.{"main.go"}, .src_artifact_ids = &.{4}, .deps = try t.ctx.list(sr.Dep, &.{try go.workspaceDep(&t.ctx, "//libs/go:go-workspace", ws)}) }, attrs);
}

test "builds the package from its workspace root into dist on the target and copies it into the workspace" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try t.run(@This(), try binInput(&t, &.{}));
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"dist/libs/go/cmd/hello/hello"}), a.outputs);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"go"}), a.toolchains);
    try std.testing.expectEqualDeep(@as([]const sr.StoreRequest, &.{.{ .role = "go_modules", .label = "//libs/go:go-workspace" }}), a.stores);
    try std.testing.expect(std.mem.endsWith(u8, a.argv[2], "\n(cd 'libs/go' && 'go' 'build' '-trimpath' '-o' '../../dist/libs/go/cmd/hello/hello' './cmd/hello')"));
    try std.testing.expectEqual(sr.Exec.target, a.exec);
    try std.testing.expectEqual(sr.Exec.target, out.run_spec.?.exec);
    try std.testing.expectEqualDeep(@as([]const sr.DepsetDecl, &.{ .{ .direct = &.{4}, .transitive = &.{9} }, .{ .generated = &.{"dist/libs/go/cmd/hello/hello"} } }), out.depsets);
    try std.testing.expect(std.mem.endsWith(u8, out.run_spec.?.entrypoint[2], "\ncp \"$SINDRI_OUTPUTS\"/'dist/libs/go/cmd/hello/hello' 'dist/libs/go/cmd/hello/hello'"));
    try std.testing.expectEqualDeep(@as([]const sr.Provider, &.{ try sr.target.defaultInfo(ctx, 1), try sr.exec.provider(ctx, .{ .path = "dist/libs/go/cmd/hello/hello" }) }), out.providers);
}

test "output_path names where the binary goes, and a root package builds into dist" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try t.run(@This(), try binInput(&t, &.{.{ "output_path", testing.str("bin/hello") }}));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"bin/hello"}), out.actions[0].outputs);
    try std.testing.expect(std.mem.indexOf(u8, out.actions[0].argv[2], "'-o' '../../bin/hello'") != null);
    try std.testing.expectEqualDeep(try sr.exec.provider(ctx, .{ .path = "bin/hello" }), out.providers[1]);
    var root = try binInput(&t, &.{});
    root.pkg = "";
    root.deps = try ctx.list(sr.Dep, &.{try go.workspaceDep(ctx, "//:go-workspace", .{ .dir = "", .work = false, .store = "" })});
    const at_root = try t.run(@This(), root);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"dist/hello"}), at_root.actions[0].outputs);
    try std.testing.expect(std.mem.endsWith(u8, at_root.actions[0].argv[2], "\n'go' 'build' '-trimpath' '-o' 'dist/hello' '.'"));
    try t.expectFailure(@This(), try binInput(&t, &.{.{ "output_path", testing.str("") }}), "attribute 'output_path' must not be empty");
}

test "goos and goarch cross-compile on any platform" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try binInput(&t, &.{ .{ "goos", testing.str("linux") }, .{ "goarch", testing.str("arm64") } }));
    const a = out.actions[0];
    try std.testing.expect(std.mem.indexOf(u8, a.argv[2], "\nGOOS='linux'\nGOARCH='arm64'\nexport GOOS GOARCH\n") != null);
    try std.testing.expectEqual(sr.Exec.any, a.exec);
    try std.testing.expectEqual(sr.Exec.any, out.run_spec.?.exec);
}

test "rejects half a platform and needs the workspace" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try binInput(&t, &.{.{ "goos", testing.str("linux") }}), "attributes 'goos' and 'goarch' go together: set both or neither");
    try t.expectFailure(@This(), try binInput(&t, &.{ .{ "goos", testing.str("") }, .{ "goarch", testing.str("arm64") } }), "attributes 'goos' and 'goarch' must not be empty");
    var lone = try binInput(&t, &.{});
    lone.deps = &.{};
    try std.testing.expectError(error.RuleFailed, t.run(@This(), lone));
}
