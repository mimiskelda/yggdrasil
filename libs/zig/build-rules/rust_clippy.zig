const std = @import("std");
const sr = @import("sindri_rule");
const rust = sr.rust;
const Cmd = sr.cmd.Cmd;
const Step = sr.action.Step;

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    if (sr.attr.has(input, "target")) return ctx.fail("rust_clippy lints for the host only: remove attribute 'target'", .{});
    const runtime = try rust.zigCcRuntime(ctx, input);
    const deps = try rust.cargoDeps(ctx, input, .clippy);
    const check = try rust.freshDepsCheck(ctx, input, try lintCmd(ctx, input));
    const steps = try ctx.concat(Step, &.{ &.{rust.clippy_config}, check, &.{try clippyRun(ctx, input)} });
    return sr.target.asCheck(ctx, try rust.cachedTarget(ctx, input, .{ .target = .host, .runtime = runtime, .deps = deps, .steps = steps }));
}

fn clippySteps(ctx: *sr.Context, input: sr.Input) sr.Error![]const Step {
    return ctx.list(Step, &.{ rust.clippy_config, try clippyRun(ctx, input) });
}

fn lintCmd(ctx: *sr.Context, input: sr.Input) sr.Error!Cmd {
    return (try (try rust.cargo(ctx, "clippy")).args(ctx, try rust.packageSelector(ctx, input))).args(ctx, &.{ .{ .lit = "--all-targets" }, rust.target_arg });
}

fn clippyRun(ctx: *sr.Context, input: sr.Input) sr.Error!Step {
    return .{ .run = try (try lintCmd(ctx, input)).args(ctx, &.{ .{ .lit = "--" }, .{ .lit = "-D" }, .{ .lit = "warnings" } }) };
}

const testing = sr.testing;

fn testInput(t: *testing.Fixture, attrs: []const struct { []const u8, sr.Value }) !sr.Input {
    return t.withAttrs(.{ .pkg = "libs/rust/greet", .name = "clippy", .srcs = &.{"Cargo.toml"}, .src_artifact_ids = &.{4}, .deps = try t.ctx.list(sr.Dep, &.{ try rust.workspaceDep(&t.ctx, "//:cargo-workspace", 3), try rust.runtimeDep(&t.ctx) }) }, attrs);
}

test "writes the offline cargo config and denies clippy warnings" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const config = "printf '[net]\\noffline = true\\n[source.crates-io]\\nreplace-with = \"sindri\"\\n[source.sindri]\\ndirectory = \"%s\"\\n' \"$STORE\" > \"$CARGO_HOME/config.toml\"";
    const cases = [_]struct { attrs: []const struct { []const u8, sr.Value }, selector: []const u8 }{
        .{ .attrs = &.{}, .selector = "'--manifest-path' 'libs/rust/greet/Cargo.toml'" },
        .{ .attrs = &.{.{ "package", testing.str("greet-cli") }}, .selector = "'-p' 'greet-cli'" },
    };
    for (cases) |c| {
        const clippy = try ctx.print("'cargo_offline' 'clippy' {s} '--all-targets' '--target' \"$TARGET\" '--' '-D' 'warnings'", .{c.selector});
        const want = try std.mem.join(ctx.arena, "\n", &.{ "set -eu", config, clippy });
        try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", want, "--" }), try sr.action.render(ctx, try clippySteps(ctx, try testInput(&t, c.attrs)), .sandbox));
    }
}

test "lints in one cached check action" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const input = try testInput(&t, &.{});
    const out = try t.run(@This(), input);
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    try std.testing.expectEqualDeep(try sr.action.render(ctx, try ctx.concat(Step, &.{ try rust.prelude(ctx, .host, "zig-cc-runtime"), try clippySteps(ctx, input) }), .sandbox), a.argv);
    try std.testing.expectEqual(@as(usize, 0), a.outputs.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "rust", "zig" }), a.toolchains);
    try std.testing.expectEqualDeep(@as([]const sr.StoreRequest, &.{.{ .role = "cargo_crates", .label = "//:cargo-workspace" }}), a.stores);
    try std.testing.expect(out.run_spec != null);
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);
}

test "rejects a target" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try testInput(&t, &.{.{ "target", testing.str("x86_64-unknown-linux-gnu") }}), "rust_clippy lints for the host only: remove attribute 'target'");
}
