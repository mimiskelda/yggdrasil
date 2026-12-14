const std = @import("std");
const sr = @import("sindri_rule");
const attr = sr.attr;
const buf = sr.buf;
const bun = sr.bun;
const Cmd = sr.cmd.Cmd;
const Step = sr.action.Step;

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try attr.alwaysChecks(ctx, input, "buf_generate_check");
    const generator = try buf.generator(ctx, input);
    const extra = try ctx.concat([]const u8, &.{ &buf.toolchains, try buf.generatorToolchains(ctx, generator) });
    var out = try bun.cachedTarget(ctx, input, .{ .steps = try checkSteps(ctx, generator, try buf.pluginBinaries(ctx, input)), .install = true });
    if (out.run_spec) |*spec| spec.toolchains = try bun.runToolchains(ctx, extra);
    const actions = try ctx.arena.dupe(sr.Action, out.actions);
    for (actions) |*a| a.toolchains = try ctx.concat([]const u8, &.{ a.toolchains, extra });
    out.actions = actions;
    return sr.target.asCheck(ctx, out);
}

fn checkSteps(ctx: *sr.Context, generator: Cmd, binaries: []const []const u8) sr.Error![]const Step {
    const built: []const Step = if (binaries.len == 0) &.{} else &.{.{ .require_files = .{ .files = binaries, .hint = "add the target that builds this plugin to this target's deps" } }};
    return ctx.concat(Step, &.{ &.{buf.require_workspace}, built, &.{.{ .run = try (try generator.flag(ctx, "--check")).rest(ctx) }} });
}

const testing = sr.testing;

const in_workspace: sr.Input = .{ .deps = &.{testing.bun_workspace} };

const layout = [_]struct { []const u8, std.json.Value }{
    .{ "scope", testing.str("acme") },
    .{ "header", testing.str("Generated. DO NOT EDIT.") },
    .{ "gen_root", testing.str("gen") },
};

fn expectAction(t: *testing.Fixture, attrs: []const struct { []const u8, std.json.Value }, generator: Cmd) !void {
    const ctx = &t.ctx;
    const commands = try bun.commandsOf(ctx, try t.run(@This(), try t.withAttrs(in_workspace, attrs)));
    const steps = try ctx.concat(Step, &.{ try bun.actionPrelude(ctx, true), try checkSteps(ctx, generator, &.{}) });
    try std.testing.expectEqualDeep(try sr.action.render(ctx, steps, .sandbox), commands.action.?);
}

test "checks the generator's output in a cached action after an offline install" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try expectAction(&t, &layout, try Cmd.init("bun").args(ctx, &.{
        .{ .toolchain_path = .{ .name = "rule_scripts", .path = "buf-generate.ts" } },
        sr.cmd.Arg.optOf("--scope", .{ .lit = "acme" }),
        sr.cmd.Arg.optEqOf("--header", .{ .lit = "Generated. DO NOT EDIT." }),
        sr.cmd.Arg.optEqOf("--gen-root", .{ .lit = "gen" }),
    }));
    try expectAction(&t, &(layout ++ .{.{ "trees", try t.strs(&.{"go/*"}) }}), try Cmd.init("bun").args(ctx, &.{
        .{ .toolchain_path = .{ .name = "rule_scripts", .path = "buf-generate.ts" } },
        sr.cmd.Arg.optOf("--scope", .{ .lit = "acme" }),
        sr.cmd.Arg.optEqOf("--header", .{ .lit = "Generated. DO NOT EDIT." }),
        sr.cmd.Arg.optEqOf("--gen-root", .{ .lit = "gen" }),
        sr.cmd.Arg.optOf("--tree", .{ .lit = "go/*" }),
    }));
    try expectAction(&t, &.{.{ "generator", testing.str("tools/gen.ts") }}, try Cmd.init("bun").input(ctx, "tools/gen.ts"));
    try t.expectFailure(@This(), try t.withAttrs(in_workspace, &.{.{ "check", .{ .bool = true } }}), "`buf_generate_check` always checks; remove `check`");
}

test "requires the Buf workspace and adds buf and the generator's toolchains" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try t.withAttrs(in_workspace, &layout));
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const script = out.actions[0].argv[2];
    try std.testing.expect(std.mem.indexOf(u8, script, "'buf.yaml'") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "add //:buf-workspace") != null);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "bun", "buf", "rule_scripts" }), out.actions[0].toolchains);
    try std.testing.expectEqualDeep(@as([]const sr.StoreRequest, &.{.{ .role = "bun_packages", .label = "//:bun-workspace" }}), out.actions[0].stores);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "bun", "buf", "rule_scripts" }), out.run_spec.?.toolchains);
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);
}

test "stops with a hint when a declared plugin binary is not among the inputs" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const attrs = layout ++ .{.{ "plugin_binaries", try t.strs(&.{"tools/gen/bin/protoc-gen-zig"}) }};
    const script = (try t.run(@This(), try t.withAttrs(in_workspace, &attrs))).actions[0].argv[2];
    const require = std.mem.indexOf(u8, script, "for sindri_f in 'tools/gen/bin/protoc-gen-zig'; do").?;
    try std.testing.expect(std.mem.indexOf(u8, script, "add the target that builds this plugin to this target'\\''s deps") != null);
    try std.testing.expect(require < std.mem.indexOf(u8, script, "buf-generate.ts").?);
}
