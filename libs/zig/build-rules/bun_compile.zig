const std = @import("std");
const sr = @import("sindri_rule");
const attr = sr.attr;
const target = sr.target;
const bun = sr.bun;
const exec = sr.exec;
const Cmd = sr.cmd.Cmd;
const Arg = sr.cmd.Arg;
const Step = sr.action.Step;

pub const declared_providers = .{ "DefaultInfo", "ExecutableInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const output_path = try attr.requiredString(ctx, input, "output_path");
    const steps = try compileSteps(ctx, input);
    const hermetic = try bun.hermetic(ctx, input);
    const native = nativeFlags(try attr.optionalStringList(ctx, input, "flags"));
    const out = try bun.cachedOrRun(ctx, input, hermetic, .{ .steps = steps, .install = true });
    return exec.addProvider(ctx, try target.onTargetIf(ctx, out, native), .{ .path = output_path });
}

fn nativeFlags(flags: []const []const u8) bool {
    var value_next = false;
    for (flags) |f| {
        if (value_next) {
            if (std.mem.indexOf(u8, f, "darwin") == null) return false;
            value_next = false;
        } else if (std.mem.eql(u8, f, "--target")) {
            value_next = true;
        } else if (std.mem.startsWith(u8, f, "--target=")) {
            if (std.mem.indexOf(u8, f["--target=".len..], "darwin") == null) return false;
        }
    }
    return true;
}

fn compileSteps(ctx: *sr.Context, input: sr.Input) sr.Error![]const Step {
    const entry = try attr.requiredString(ctx, input, "entry_point");
    const output_path = try attr.requiredString(ctx, input, "output_path");
    const aot = try attr.boolOr(ctx, input, "aot", true);
    const flags = try attr.optionalStringList(ctx, input, "flags");
    var steps: std.ArrayList(Step) = .empty;
    if (attr.string(input, "package_name")) |pkg| {
        if (pkg.len > 0) {
            const build = try (try (try Cmd.init("bun").arg(ctx, "run")).opt(ctx, "--filter", try ctx.print("{s}...", .{pkg}))).arg(ctx, "build");
            try steps.append(ctx.arena, .{ .run = build });
        }
    }
    const flag_args = try ctx.arena.alloc(Arg, flags.len);
    for (flags, flag_args) |f, *a| a.* = .{ .lit = f };
    const compile = try (try (try (try (try Cmd.init("bun").arg(ctx, "build"))
        .input(ctx, try target.workspacePath(ctx, input, entry)))
        .args(ctx, &.{ Arg.optOf("--outfile", .{ .out = output_path }), .{ .lit = "--compile" } }))
        .args(ctx, if (aot) &.{.{ .lit = "--aot" }} else &.{}))
        .args(ctx, flag_args);
    try steps.append(ctx.arena, .{ .mkdir_parent = .{ .out = output_path } });
    try steps.append(ctx.arena, .{ .run = try compile.rest(ctx) });
    return steps.items;
}

const testing = sr.testing;

const native_input: sr.Input = .{ .label = "//apps/regent:native", .pkg = "apps/regent", .name = "native", .deps = &.{testing.bun_workspace} };

const entry_attr: struct { []const u8, sr.Value } = .{ "entry_point", testing.str("native/cli.ts") };
const output_attr: struct { []const u8, sr.Value } = .{ "output_path", testing.str("dist/regent") };

fn rendered(ctx: *sr.Context, input: sr.Input) ![]const []const u8 {
    return sr.action.render(ctx, try compileSteps(ctx, input), .workspace);
}

fn sh(ctx: *sr.Context, script: []const u8) ![]const []const u8 {
    return ctx.list([]const u8, &.{ "/bin/sh", "-c", script, "--" });
}

test "compiles the entry point, building the package's dependencies first, and names a missing or malformed attribute" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try std.testing.expectEqualDeep(
        try sh(ctx, "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\nmkdir -p \"$(dirname 'dist/regent')\"\nexec 'bun' 'build' 'apps/regent/native/cli.ts' '--outfile' 'dist/regent' '--compile' '--aot' \"$@\""),
        try rendered(ctx, try t.withAttrs(native_input, &.{ entry_attr, output_attr })),
    );
    try std.testing.expectEqualDeep(
        try sh(ctx, "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' 'run' '--filter' '@mimiskelda/regent-cli...' 'build'\nmkdir -p \"$(dirname 'dist/regent')\"\nexec 'bun' 'build' 'apps/regent/native/cli.ts' '--outfile' 'dist/regent' '--compile' '--minify' \"$@\""),
        try rendered(ctx, try t.withAttrs(native_input, &.{ entry_attr, output_attr, .{ "aot", .{ .bool = false } }, .{ "flags", try t.strs(&.{"--minify"}) }, .{ "package_name", testing.str("@mimiskelda/regent-cli") } })),
    );
    try std.testing.expectError(error.RuleFailed, compileSteps(ctx, try t.withAttrs(native_input, &.{output_attr})));
    try std.testing.expectEqualStrings("missing required string attribute 'entry_point'", ctx.message);
    try std.testing.expectError(error.RuleFailed, compileSteps(ctx, try t.withAttrs(native_input, &.{entry_attr})));
    try std.testing.expectEqualStrings("missing required string attribute 'output_path'", ctx.message);
    try std.testing.expectError(error.RuleFailed, compileSteps(ctx, try t.withAttrs(native_input, &.{ entry_attr, output_attr, .{ "aot", testing.str("no") } })));
    try std.testing.expectEqualStrings("attribute 'aot' must be a boolean", ctx.message);
}

test "caches the compile in the sandbox or runs it in the workspace, and provides the executable either way" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const required = try t.withAttrs(native_input, &.{ entry_attr, output_attr });
    const cached = try t.run(@This(), required);
    const run = try t.run(@This(), try t.withAttrs(native_input, &.{ entry_attr, output_attr, .{ "hermetic", .{ .bool = false } } }));
    const steps = try compileSteps(ctx, required);
    try std.testing.expectEqual(@as(usize, 1), cached.actions.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"dist/regent"}), cached.actions[0].outputs);
    try std.testing.expectEqualDeep(try sr.action.render(ctx, try ctx.concat(Step, &.{ try bun.actionPrelude(ctx, true), steps }), .sandbox), cached.actions[0].argv);
    try std.testing.expectEqual(@as(usize, 0), run.actions.len);
    try std.testing.expectEqualDeep(try sr.action.render(ctx, try ctx.concat(Step, &.{ &.{bun.workspace_install}, steps }), .workspace), run.run_spec.?.entrypoint);
    const provider = try exec.provider(ctx, .{ .path = "dist/regent" });
    for ([_]sr.Output{ cached, run }) |out| {
        try std.testing.expectEqualDeep(provider, out.providers[out.providers.len - 1]);
    }
}

test "runs on the target unless a --target flag names a non-darwin platform" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const cases = [_]struct { []const []const u8, sr.Exec }{
        .{ &.{ "--minify", "--target=bun-darwin-arm64" }, .target },
        .{ &.{ "--target", "bun-darwin-x64" }, .target },
        .{ &.{"--target=bun-linux-x64"}, .any },
        .{ &.{ "--target", "bun-linux-arm64", "--minify" }, .any },
    };
    const plain = try t.run(@This(), try t.withAttrs(native_input, &.{ entry_attr, output_attr }));
    try std.testing.expectEqual(sr.Exec.target, plain.actions[0].exec);
    try std.testing.expectEqual(sr.Exec.target, plain.run_spec.?.exec);
    for (cases) |c| {
        const out = try t.run(@This(), try t.withAttrs(native_input, &.{ entry_attr, output_attr, .{ "flags", try t.strs(c[0]) } }));
        try std.testing.expectEqual(@as(usize, 1), out.actions.len);
        try std.testing.expectEqual(c[1], out.actions[0].exec);
        try std.testing.expectEqual(c[1], out.run_spec.?.exec);
    }
    const run = try t.run(@This(), try t.withAttrs(native_input, &.{ entry_attr, output_attr, .{ "hermetic", .{ .bool = false } } }));
    try std.testing.expectEqual(@as(usize, 0), run.actions.len);
    try std.testing.expectEqual(sr.Exec.target, run.run_spec.?.exec);
}
