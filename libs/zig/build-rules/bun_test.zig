const std = @import("std");
const sr = @import("sindri_rule");
const attr = sr.attr;
const target = sr.target;
const bun = sr.bun;
const Cmd = sr.cmd.Cmd;
const Arg = sr.cmd.Arg;
const Step = sr.action.Step;

pub const declared_providers = .{ "DefaultInfo", "TestInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const steps = try testSteps(ctx, input);
    const hermetic = try bun.hermetic(ctx, input);
    const extra_env = try attr.optionalStringList(ctx, input, "pass_through_env");
    if (hermetic and extra_env.len > 0) return ctx.fail("`pass_through_env` needs `hermetic #false`: a cached test runs without host variables", .{});
    const env = try ctx.concat([]const u8, &.{ &.{"XDG_*"}, extra_env });
    return target.asTest(ctx, try bun.cachedOrRun(ctx, input, hermetic, .{ .steps = steps, .install = true, .extra_env = env }));
}

fn testSteps(ctx: *sr.Context, input: sr.Input) sr.Error![]const Step {
    const paths = try attr.optionalStringList(ctx, input, "paths");
    const exclude = try attr.optionalStringList(ctx, input, "exclude");
    if (paths.len > 0) {
        const args = try ctx.arena.alloc(Arg, exclude.len + paths.len);
        for (exclude, args[0..exclude.len]) |p, *a| a.* = Arg.optEqOf("--path-ignore-patterns", .{ .lit = p });
        for (paths, args[exclude.len..]) |p, *a| a.* = .{ .in = try asPath(ctx, p) };
        const cmd = try (try (try Cmd.init("bun").arg(ctx, "test")).args(ctx, args)).rest(ctx);
        return ctx.list(Step, &.{.{ .run = cmd }});
    }
    const pkg = attr.string(input, "package_name") orelse return ctx.fail("`bun_test` needs `paths` or `package_name`; `./sindri test //...` runs every package's tests", .{});
    const build = try (try (try Cmd.init("bun").arg(ctx, "run")).opt(ctx, "--filter", try ctx.print("{s}...", .{pkg}))).arg(ctx, "build");
    const run = try (try (try (try Cmd.init("bun").arg(ctx, "run")).opt(ctx, "--filter", pkg)).arg(ctx, "test")).rest(ctx);
    return ctx.list(Step, &.{ .{ .run = build }, .{ .run = run } });
}

fn asPath(ctx: *sr.Context, path: []const u8) sr.Error![]const u8 {
    if (std.mem.startsWith(u8, path, "/") or std.mem.startsWith(u8, path, "./")) return path;
    return ctx.print("./{s}", .{path});
}

const testing = sr.testing;

const blank: sr.Input = .{ .deps = &.{testing.bun_workspace} };

const result_pkg: struct { []const u8, sr.Value } = .{ "package_name", testing.str("@mimiskelda/result") };

fn commands(ctx: *sr.Context, input: sr.Input) ![]const []const []const u8 {
    const steps = try testSteps(ctx, input);
    const out = try ctx.arena.alloc([]const []const u8, steps.len);
    for (steps, out) |s, *o| o.* = switch (s) {
        .run => |c| try c.render(ctx),
        else => &.{},
    };
    return out;
}

test "tests the paths with the exclusions, or builds and tests the package" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try std.testing.expectEqualDeep(
        @as([]const []const []const u8, &.{&.{ "bun", "test", "./.github/actions", "./tools", "/abs", "$@" }}),
        try commands(ctx, try t.withAttrs(blank, &.{ result_pkg, .{ "paths", try t.strs(&.{ ".github/actions", "./tools", "/abs" }) } })),
    );
    try std.testing.expectEqualDeep(
        @as([]const []const []const u8, &.{&.{ "bun", "test", "--path-ignore-patterns=tools/a.test.ts", "--path-ignore-patterns=tools/b/**", "./tools", "$@" }}),
        try commands(ctx, try t.withAttrs(blank, &.{ .{ "paths", testing.str("tools") }, .{ "exclude", try t.strs(&.{ "tools/a.test.ts", "tools/b/**" }) } })),
    );
    try std.testing.expectEqualDeep(
        @as([]const []const []const u8, &.{ &.{ "bun", "run", "--filter", "@mimiskelda/result...", "build" }, &.{ "bun", "run", "--filter", "@mimiskelda/result", "test", "$@" } }),
        try commands(ctx, try t.withAttrs(blank, &.{result_pkg})),
    );
    try std.testing.expectError(error.RuleFailed, commands(ctx, blank));
    try std.testing.expectEqualStrings("`bun_test` needs `paths` or `package_name`; `./sindri test //...` runs every package's tests", ctx.message);
}

test "caches the test in the sandbox, or runs it in the workspace with the XDG variables" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const cmd = try (try (try Cmd.init("bun").arg(ctx, "test")).input(ctx, "./a")).rest(ctx);
    const cached = try t.run(@This(), try t.withAttrs(blank, &.{.{ "paths", testing.str("a") }}));
    const workspace = try t.run(@This(), try t.withAttrs(blank, &.{ .{ "paths", testing.str("a") }, .{ "hermetic", .{ .bool = false } } }));
    try std.testing.expectEqual(@as(usize, 1), cached.actions.len);
    try std.testing.expectEqualDeep(try sr.action.render(ctx, try ctx.concat(Step, &.{ try bun.actionPrelude(ctx, true), &.{.{ .run = cmd }} }), .sandbox), cached.actions[0].argv);
    try std.testing.expectEqual(@as(usize, 0), workspace.actions.len);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "/bin/sh", "-c", "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'test' './a' \"$@\"", "--" }),
        workspace.run_spec.?.entrypoint,
    );
    try std.testing.expect(!sr.contains(cached.run_spec.?.pass_through_env, "XDG_*"));
    try std.testing.expect(sr.contains(workspace.run_spec.?.pass_through_env, "XDG_*"));
}

test "hermetic must be a boolean" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try t.withAttrs(blank, &.{ .{ "hermetic", testing.num("0") }, .{ "paths", testing.str("a") } }), "attribute 'hermetic' must be a boolean");
}

test "passes host variables through only when not hermetic" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const env: struct { []const u8, sr.Value } = .{ "pass_through_env", try t.strs(&.{ "SINDRI_ZIG", "SINDRI_BUN" }) };
    const out = try t.run(@This(), try t.withAttrs(blank, &.{ .{ "paths", testing.str("a") }, .{ "hermetic", .{ .bool = false } }, env }));
    const pass = out.run_spec.?.pass_through_env;
    for ([_][]const u8{ "SINDRI_ZIG", "SINDRI_BUN", "XDG_*" }) |name| try std.testing.expect(sr.contains(pass, name));
    try t.expectFailure(@This(), try t.withAttrs(blank, &.{ .{ "paths", testing.str("a") }, env }), "`pass_through_env` needs `hermetic #false`: a cached test runs without host variables");
}

test "is a test" {
    var t = testing.Fixture.init();
    defer t.deinit();
    for ([_][]const struct { []const u8, sr.Value }{
        &.{.{ "paths", testing.str("a") }},
        &.{result_pkg},
        &.{ result_pkg, .{ "hermetic", .{ .bool = false } } },
    }) |attrs| {
        const out = try t.run(@This(), try t.withAttrs(blank, attrs));
        try std.testing.expectEqualDeep(target.test_info, out.providers[out.providers.len - 1]);
    }
}
