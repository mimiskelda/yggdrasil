const std = @import("std");
const sr = @import("sindri_rule");
const attr = sr.attr;
const target = sr.target;
const bun = sr.bun;
const Cmd = sr.cmd.Cmd;
const Arg = sr.cmd.Arg;

pub const declared_providers = .{"DefaultInfo"};

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const entries = try attr.stringList(ctx, input, "entry_points");
    if (entries.len == 0) return ctx.fail("attribute 'entry_points' must not be empty", .{});
    const flags = try attr.optionalStringList(ctx, input, "flags");
    const build_target = attr.stringOr(input, "target", "bun");
    const outdir = try outdirOf(ctx, input);
    const flag_args = try ctx.arena.alloc(Arg, flags.len);
    for (flags, flag_args) |f, *a| a.* = .{ .lit = f };
    const entry_args = try ctx.arena.alloc(Arg, entries.len);
    for (entries, entry_args) |e, *a| a.* = .{ .in = try target.workspacePath(ctx, input, e) };
    const build = try (try (try (try (try (try Cmd.init("bun").arg(ctx, "build"))
        .optEq(ctx, "--target", build_target))
        .optEq(ctx, "--outdir", outdir))
        .args(ctx, flag_args))
        .args(ctx, entry_args))
        .rest(ctx);
    const hermetic = try bun.hermetic(ctx, input);
    const outs: []const []const u8 = if (!hermetic)
        &.{}
    else if (attr.has(input, "outs"))
        try attr.stringList(ctx, input, "outs")
    else blk: {
        const names = try ctx.arena.alloc([]const u8, entries.len);
        for (entries, names) |e, *n| n.* = try jsName(ctx, e);
        break :blk names;
    };
    const extra = try ctx.arena.alloc([]const u8, outs.len);
    for (outs, extra) |o, *x| x.* = try ctx.print("{s}/{s}", .{ outdir, o });
    return bun.cachedOrRun(ctx, input, hermetic, .{ .steps = try ctx.list(sr.action.Step, &.{.{ .run = build }}), .install = true, .extra_outputs = extra });
}

fn outdirOf(ctx: *sr.Context, input: sr.Input) sr.Error![]const u8 {
    const default = if (input.pkg.len == 0) "dist" else try ctx.print("dist/{s}", .{input.pkg});
    return attr.stringOr(input, "outdir", default);
}

fn jsName(ctx: *sr.Context, entry: []const u8) sr.Error![]const u8 {
    const base = if (std.mem.lastIndexOfScalar(u8, entry, '/')) |i| entry[i + 1 ..] else entry;
    if (std.mem.lastIndexOfScalar(u8, base, '.')) |i| {
        if (i > 0) return ctx.print("{s}.js", .{base[0..i]});
    }
    return ctx.print("{s}.js", .{base});
}

const testing = sr.testing;

const build_input: sr.Input = .{ .label = "//libs/ts/result:build", .pkg = "libs/ts/result", .name = "build", .deps = &.{testing.bun_workspace} };

fn sh(ctx: *sr.Context, lines: []const []const u8) ![]const []const u8 {
    return ctx.list([]const u8, &.{ "/bin/sh", "-c", try std.mem.join(ctx.arena, "\n", lines), "--" });
}

test "replays the cached build into the workspace or runs it there when not hermetic, and names a missing or empty entry_points" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const attrs = [_]struct { []const u8, sr.Value }{
        .{ "entry_points", try t.strs(&.{ "a.ts", "b.ts" }) },
        .{ "target", testing.str("node") },
        .{ "outdir", testing.str("out") },
        .{ "flags", testing.str("--minify") },
    };
    const build_line = "exec 'bun' 'build' '--target=node' '--outdir=out' '--minify' 'libs/ts/result/a.ts' 'libs/ts/result/b.ts' \"$@\"";
    const cached = sr.action.scriptLines(
        \\set -eu
        \\SINDRI_OUTPUTS="$PWD"
        \\cd "$SINDRI_WORKSPACE_ROOT"
        \\mkdir -p "$(dirname 'out/a.js')"
        \\rm -f 'out/a.js'
        \\cp "$SINDRI_OUTPUTS"/'out/a.js' 'out/a.js'
        \\mkdir -p "$(dirname 'out/b.js')"
        \\rm -f 'out/b.js'
        \\cp "$SINDRI_OUTPUTS"/'out/b.js' 'out/b.js'
        \\[ "$#" -gt 0 ] || exit 0
        \\'bun' "$SINDRI_TOOLCHAIN_RULE_SCRIPTS"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2
    );
    const workspace = sr.action.scriptLines(
        \\set -eu
        \\cd "$SINDRI_WORKSPACE_ROOT"
        \\'bun' "$SINDRI_TOOLCHAIN_RULE_SCRIPTS"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2
    );
    const hermetic = try bun.commandsOf(ctx, try t.run(@This(), try t.withAttrs(build_input, &attrs)));
    try std.testing.expectEqualDeep(try sh(ctx, try ctx.concat([]const u8, &.{ cached, &.{build_line} })), hermetic.entrypoint);
    const run = try bun.commandsOf(ctx, try t.run(@This(), try t.withAttrs(build_input, &(attrs ++ .{.{ "hermetic", sr.Value{ .bool = false } }}))));
    try std.testing.expectEqualDeep(try sh(ctx, try ctx.concat([]const u8, &.{ workspace, &.{build_line} })), run.entrypoint);
    try std.testing.expectEqual(@as(?[]const []const u8, null), run.action);
    try t.expectFailure(@This(), build_input, "missing required attribute 'entry_points'");
    try t.expectFailure(@This(), try t.withAttrs(build_input, &.{.{ "entry_points", try t.strs(&.{}) }}), "attribute 'entry_points' must not be empty");
}

test "declares one .js output per entry point in the outdir, or the outs given" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const named = try t.run(@This(), try t.withAttrs(build_input, &.{.{ "entry_points", try t.strs(&.{ "index.ts", "src/cli.tsx", ".hidden", "noext" }) }}));
    try std.testing.expectEqual(@as(usize, 1), named.actions.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "dist/libs/ts/result/index.js", "dist/libs/ts/result/cli.js", "dist/libs/ts/result/.hidden.js", "dist/libs/ts/result/noext.js" }), named.actions[0].outputs);
    const listed = try t.run(@This(), try t.withAttrs(build_input, &.{ .{ "entry_points", testing.str("index.ts") }, .{ "outdir", testing.str("out") }, .{ "outs", try t.strs(&.{ "index.js", "chunk.js" }) } }));
    try std.testing.expectEqual(@as(usize, 1), listed.actions.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "out/index.js", "out/chunk.js" }), listed.actions[0].outputs);
}

test "builds in the sandbox with an offline install, into dist/<package> or dist at the root" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    var root_input = build_input;
    root_input.pkg = "";
    for ([_]struct { sr.Input, []const u8, []const u8 }{
        .{ build_input, "dist/libs/ts/result", "libs/ts/result/index.ts" },
        .{ root_input, "dist", "index.ts" },
    }) |c| {
        const cmds = try bun.commandsOf(ctx, try t.run(@This(), try t.withAttrs(c[0], &.{.{ "entry_points", testing.str("index.ts") }})));
        const build = try (try (try (try (try Cmd.init("bun").arg(ctx, "build")).optEq(ctx, "--target", "bun")).optEq(ctx, "--outdir", c[1])).input(ctx, c[2])).rest(ctx);
        const expected = try sr.action.render(ctx, try ctx.concat(sr.action.Step, &.{ try bun.actionPrelude(ctx, true), &.{.{ .run = build }} }), .sandbox);
        try std.testing.expectEqualDeep(expected, cmds.action.?);
    }
}
