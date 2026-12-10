const std = @import("std");
const sr = @import("sindri_rule");
const rust = sr.rust;
const Cmd = sr.cmd.Cmd;
const Step = sr.action.Step;

pub const declared_providers = .{ "DefaultInfo", "TestInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    if (sr.attr.has(input, "target")) return ctx.fail("rust_test runs on the host only: remove attribute 'target'", .{});
    const runtime = try rust.zigCcRuntime(ctx, input);
    const deps = try rust.cargoDeps(ctx, input, .@"test");
    const check = try rust.freshDepsCheck(ctx, input, try (try testCmd(ctx, input)).arg(ctx, "--no-run"));
    const steps = try ctx.concat(Step, &.{ check, &.{.{ .run = try testCmd(ctx, input) }} });
    const out = try rust.cachedTarget(ctx, input, .{ .target = .host, .runtime = runtime, .deps = deps, .steps = steps });
    return sr.target.onTarget(ctx, try sr.target.asTest(ctx, out));
}

fn testCmd(ctx: *sr.Context, input: sr.Input) sr.Error!Cmd {
    return (try (try rust.cargo(ctx, "test")).args(ctx, try rust.packageSelector(ctx, input))).args(ctx, &.{rust.target_arg});
}

const testing = sr.testing;

fn testInput(t: *testing.Fixture, attrs: []const struct { []const u8, sr.Value }) !sr.Input {
    return t.withAttrs(.{ .pkg = "libs/rust/greet", .name = "test", .srcs = &.{"Cargo.toml"}, .src_artifact_ids = &.{4}, .deps = try t.ctx.list(sr.Dep, &.{ try rust.workspaceDep(&t.ctx, "//:cargo-workspace", 3), try rust.runtimeDep(&t.ctx) }) }, attrs);
}

test "tests the crate or the named package for the host target" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "cargo_offline", "test", "--manifest-path", "libs/rust/greet/Cargo.toml", "--target", "$TARGET" }), try (try testCmd(ctx, try testInput(&t, &.{}))).render(ctx));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "cargo_offline", "test", "-p", "greet-cli", "--target", "$TARGET" }), try (try testCmd(ctx, try testInput(&t, &.{.{ "package", testing.str("greet-cli") }}))).render(ctx));
}

test "runs cargo test in one cached action on the target" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const input = try testInput(&t, &.{});
    const out = try t.run(@This(), input);
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    try std.testing.expectEqualDeep(try sr.action.render(ctx, try ctx.concat(Step, &.{ try rust.prelude(ctx, .host, "zig-cc-runtime"), &.{.{ .run = try testCmd(ctx, input) }} }), .sandbox), a.argv);
    try std.testing.expectEqual(@as(usize, 0), a.outputs.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "rust", "zig" }), a.toolchains);
    try std.testing.expectEqualDeep(@as([]const sr.StoreRequest, &.{.{ .role = "cargo_crates", .label = "//:cargo-workspace" }}), a.stores);
    try std.testing.expect(sr.target.provider(.{ .label = "", .providers = out.providers }, "TestInfo") != null);
    try std.testing.expectEqual(sr.Exec.target, a.exec);
    try std.testing.expectEqual(sr.Exec.target, out.run_spec.?.exec);
}

test "rejects a target and requires the zig cc runtime" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try testInput(&t, &.{.{ "target", testing.str("x86_64-unknown-linux-gnu") }}), "rust_test runs on the host only: remove attribute 'target'");
    var no_deps = try testInput(&t, &.{});
    no_deps.deps = &.{};
    try t.expectFailure(@This(), no_deps, "no dep provides ZigCcRuntimeInfo: add //:zig-cc-runtime to this target's deps");
}
