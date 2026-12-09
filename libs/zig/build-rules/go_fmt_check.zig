const std = @import("std");
const sr = @import("sindri_rule");
const go = sr.go;
const Cmd = sr.cmd.Cmd;
const Arg = sr.cmd.Arg;
const Step = sr.action.Step;

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

const report_lines = sr.action.scriptLines(
    \\if [ -s .sindri-gofmt-unformatted ]; then
    \\  printf 'not formatted with gofmt (run ./sindri run %s):\n' "$FIX" >&2
    \\  sed 's/^/  /' .sindri-gofmt-unformatted >&2
    \\  exit 1
    \\fi
);

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try sr.attr.alwaysChecks(ctx, input, "go_fmt_check");
    const srcs = try go.goSrcs(ctx, input);
    const files = try ctx.arena.alloc(Arg, srcs.len);
    for (srcs, files) |p, *f| f.* = .{ .in = p };
    const steps = [_]Step{
        .{ .run_to = .{ .cmd = try (try Cmd.init("gofmt").arg(ctx, "-l")).args(ctx, files), .dest = .{ .lit = ".sindri-gofmt-unformatted" } } },
        .{ .script = .{ .lines = report_lines, .vars = try ctx.list(sr.action.ScriptVar, &.{.{ .name = "FIX", .value = .{ .lit = try go.fixLabel(ctx, input.pkg, "fmt") } }}) } },
        .{ .run = try (try Cmd.init("printf").arg(ctx, "%s is formatted\\n")).args(ctx, files) },
    };
    var a = try sr.action.Action.init(0).steps(ctx, &steps);
    a = try a.toolchains(ctx, &.{go.toolchain});
    return sr.target.asCheck(ctx, try go.cachedOutput(ctx, input, try a.build(ctx)));
}

const testing = sr.testing;

const fmt_input: sr.Input = .{ .pkg = "libs/go/greeting", .name = "fmt-check", .srcs = &.{ "greeting.go", "data/hello.txt" }, .src_artifact_ids = &.{ 1, 2 } };

test "lists the unformatted .go srcs in a cached action and names the fix" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), fmt_input);
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    try std.testing.expectEqualStrings(
        \\set -eu
        \\'gofmt' '-l' 'libs/go/greeting/greeting.go' >'.sindri-gofmt-unformatted'
        \\FIX='//libs/go/greeting:fmt'
        \\if [ -s .sindri-gofmt-unformatted ]; then
        \\  printf 'not formatted with gofmt (run ./sindri run %s):\n' "$FIX" >&2
        \\  sed 's/^/  /' .sindri-gofmt-unformatted >&2
        \\  exit 1
        \\fi
        \\'printf' '%s is formatted\n' 'libs/go/greeting/greeting.go'
    , a.argv[2]);
    try std.testing.expectEqual(@as(usize, 0), a.outputs.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"go"}), a.toolchains);
    try std.testing.expectEqual(sr.Exec.any, a.exec);
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);
}

test "needs a .go file and always checks" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), .{ .name = "fmt-check" }, "attribute 'srcs' must name at least one .go file");
    try t.expectFailure(@This(), try t.withAttrs(fmt_input, &.{.{ "check", .{ .bool = false } }}), "`go_fmt_check` always checks; remove `check`");
}
