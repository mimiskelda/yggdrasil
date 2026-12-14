const std = @import("std");
const sr = @import("sindri_rule");
const go = sr.go;

pub const declared_providers = .{ "DefaultInfo", "ExecutableInfo" };

const Platform = sr.go_pkg.Platform;

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const platform = try crossPlatform(ctx, input);
    const out_path = sr.attr.stringOr(input, "output_path", try defaultOutput(ctx, input));
    if (out_path.len == 0) return ctx.fail("attribute 'output_path' must not be empty", .{});
    const out = if (platform) |p| try sr.go_pkg.crossBinary(ctx, input, out_path, p) else try sr.go_pkg.binary(ctx, input, out_path);
    return sr.exec.addProvider(ctx, try sr.target.onTarget(ctx, out), .{ .path = out_path });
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
    const ws = try sr.go_pkg.workspaceFixture(&t.ctx, .{ .dir = "libs/go", .work = false, .store = "//libs/go:go-workspace" }, &.{});
    return t.withAttrs(try sr.go_pkg.joinFixtures(&t.ctx, .{ .pkg = "libs/go/cmd/hello", .name = "hello", .srcs = &.{"main.go"}, .src_artifact_ids = &.{4} }, &.{ws}), attrs);
}

test "compiles and links the package on the target from its deps' archives into dist and copies it into the workspace" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try t.run(@This(), try binInput(&t, &.{}));
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"dist/libs/go/cmd/hello/hello"}), a.outputs);
    try std.testing.expectEqual(@as(usize, 0), a.stores.len);
    try std.testing.expect(std.mem.endsWith(u8, a.argv[2], "'-dir' 'libs/go/cmd/hello' '-o' 'dist/libs/go/cmd/hello/hello' 'libs/go/cmd/hello/main.go'"));
    try std.testing.expectEqual(sr.Exec.target, a.exec);
    try std.testing.expectEqual(sr.Exec.target, out.run_spec.?.exec);
    try std.testing.expect(std.mem.endsWith(u8, out.run_spec.?.entrypoint[2], "\ncp \"$SINDRI_OUTPUTS\"/'dist/libs/go/cmd/hello/hello' 'dist/libs/go/cmd/hello/hello'"));
    try std.testing.expectEqualDeep(try sr.exec.provider(ctx, .{ .path = "dist/libs/go/cmd/hello/hello" }), out.providers[1]);
}

test "output_path names where the binary goes" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try t.run(@This(), try binInput(&t, &.{.{ "output_path", testing.str("bin/hello") }}));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"bin/hello"}), out.actions[0].outputs);
    try std.testing.expectEqualDeep(try sr.exec.provider(ctx, .{ .path = "bin/hello" }), out.providers[1]);
    try t.expectFailure(@This(), try binInput(&t, &.{.{ "output_path", testing.str("") }}), "attribute 'output_path' must not be empty");
}

test "goos and goarch link per package on the target, from the host's archives or the workspace platform's" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try binInput(&t, &.{ .{ "goos", testing.str("linux") }, .{ "goarch", testing.str("arm64") } }));
    const a = out.actions[0];
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    try std.testing.expectEqual(@as(usize, 0), a.stores.len);
    try std.testing.expect(std.mem.indexOf(u8, a.argv[2], "if [ \"$(go env GOOS)/$(go env GOARCH)\" = 'linux/arm64' ]; then\n'go-builder' 'binary' ") != null);
    try std.testing.expect(std.mem.indexOf(u8, a.argv[2], "add \"linux/arm64\" to the platforms attribute of its go_workspace") != null);
    try std.testing.expectEqual(sr.Exec.target, a.exec);
    try std.testing.expectEqual(sr.Exec.target, out.run_spec.?.exec);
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
