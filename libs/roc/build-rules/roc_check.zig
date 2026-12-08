const std = @import("std");
const sr = @import("sindri_rule");
const target = sr.target;
const toolchain = sr.toolchain;
const Cmd = sr.cmd.Cmd;
const Arg = sr.cmd.Arg;
const Step = sr.action.Step;

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const steps = try checkSteps(ctx, input);
    return target.asCheck(ctx, try toolchain.runTarget(ctx, input, "roc", steps));
}

fn checkSteps(ctx: *sr.Context, input: sr.Input) sr.Error![]const Step {
    const srcs = try toolchain.srcArgs(ctx, input);
    const items = try ctx.arena.alloc(Arg, srcs.len + 1);
    for (srcs, items[0..srcs.len]) |p, *a| a.* = .{ .in = p };
    items[srcs.len] = .rest;
    return ctx.list(Step, &.{.{ .run_each = .{ .cmd = try Cmd.init("roc").arg(ctx, "check"), .items = items } }});
}

const testing = sr.testing;

const pkg: sr.Input = .{ .pkg = "libs/roc/rules", .srcs = &.{ "a.roc", "platform/b.roc" }, .src_artifact_ids = &.{ 1, 2 } };

test "checks each src and each argument after --, failing after the last" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const expected = "set -eu\n" ++
        "cd \"$SINDRI_WORKSPACE_ROOT\"\n" ++
        "sindri_status=0\n" ++
        "for sindri_each in 'libs/roc/rules/a.roc' 'libs/roc/rules/platform/b.roc' \"$@\"; do\n" ++
        "  'roc' 'check' \"$sindri_each\" || { printf '%s failed for %s\\n' 'roc check' \"$sindri_each\" >&2; sindri_status=1; }\n" ++
        "done\n" ++
        "[ \"$sindri_status\" -eq 0 ] || exit \"$sindri_status\"";
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", expected, "--" }), try sr.action.render(ctx, try checkSteps(ctx, pkg), .workspace));
}

test "is a roc check run target and needs srcs" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try t.run(@This(), pkg);
    const spec = out.run_spec.?;
    try std.testing.expectEqualDeep(try sr.action.render(ctx, try checkSteps(ctx, pkg), .workspace), spec.entrypoint);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"roc"}), spec.toolchains);
    try std.testing.expectEqual(@as(usize, 2), out.providers.len);
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);
    try t.expectFailure(@This(), .{}, "attribute 'srcs' must name at least one file");
}
