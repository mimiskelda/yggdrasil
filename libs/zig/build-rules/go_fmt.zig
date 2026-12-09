const std = @import("std");
const sr = @import("sindri_rule");
const go = sr.go;
const Cmd = sr.cmd.Cmd;
const Arg = sr.cmd.Arg;

pub const declared_providers = .{ "DefaultInfo", "FixInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try sr.attr.checkMoved(ctx, input, "go_fmt_check");
    return sr.target.asFix(ctx, try sr.toolchain.runTarget(ctx, input, go.toolchain, &.{.{ .run = try fmtCmd(ctx, input) }}));
}

fn fmtCmd(ctx: *sr.Context, input: sr.Input) sr.Error!Cmd {
    const srcs = try go.goSrcs(ctx, input);
    const ins = try ctx.arena.alloc(Arg, srcs.len);
    for (srcs, ins) |p, *a| a.* = .{ .in = p };
    return (try (try Cmd.init("gofmt").args(ctx, &.{ .{ .lit = "-l" }, .{ .lit = "-w" } })).args(ctx, ins)).rest(ctx);
}

const testing = sr.testing;

const fmt_input: sr.Input = .{ .pkg = "libs/go/greeting", .name = "fmt", .srcs = &.{ "greeting.go", "greeting_test.go", "data/hello.txt" }, .src_artifact_ids = &.{ 1, 2, 3 } };

test "rewrites the .go srcs in the workspace and lists what it changed" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), fmt_input);
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    const spec = out.run_spec.?;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"go"}), spec.toolchains);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\nexec 'gofmt' '-l' '-w' 'libs/go/greeting/greeting.go' 'libs/go/greeting/greeting_test.go' \"$@\"", "--" }), spec.entrypoint);
    try std.testing.expectEqual(sr.Exec.any, spec.exec);
    try std.testing.expectEqualStrings("FixInfo", out.providers[1].name);
}

test "needs a .go file and refuses check" {
    var t = testing.Fixture.init();
    defer t.deinit();
    var none = fmt_input;
    none.srcs = &.{"data/hello.txt"};
    try t.expectFailure(@This(), none, "attribute 'srcs' must name at least one .go file");
    try t.expectFailure(@This(), try t.withAttrs(fmt_input, &.{.{ "check", .{ .bool = true } }}), "attribute 'check' is gone: use the `go_fmt_check` rule for the check");
}
