const std = @import("std");
const sr = @import("sindri_rule");
const rust = sr.rust;
const Cmd = sr.cmd.Cmd;
const Arg = sr.cmd.Arg;
const Step = sr.action.Step;

pub const declared_providers = .{ "DefaultInfo", "ExecutableInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const target = try rust.target(ctx, input);
    const bin = sr.attr.stringOr(input, "bin", input.name);
    const profile = sr.attr.stringOr(input, "profile", "release");
    const output_path = sr.attr.stringOr(input, "output_path", try defaultOutput(ctx, input, bin));
    if (bin.len == 0 or profile.len == 0) return ctx.fail("attributes 'bin' and 'profile' must not be empty", .{});
    const runtime = try rust.zigCcRuntime(ctx, input);
    const deps = try rust.cargoDeps(ctx, input, .{ .build = profile });
    const b: Build = .{ .cargo_package = rust.packageName(input), .bin = bin, .profile = profile, .output_path = output_path };
    const check = try rust.freshDepsCheck(ctx, input, try buildCmd(ctx, b));
    const out = try rust.cachedTarget(ctx, input, .{ .target = target, .runtime = runtime, .deps = deps, .steps = try ctx.concat(Step, &.{ check, try buildSteps(ctx, b) }) });
    return sr.exec.addProvider(ctx, try sr.target.onTargetIf(ctx, out, rust.native(target)), .{ .path = output_path });
}

fn defaultOutput(ctx: *sr.Context, input: sr.Input, bin: []const u8) sr.Error![]const u8 {
    if (input.pkg.len == 0) return ctx.print("dist/{s}", .{bin});
    return ctx.print("dist/{s}/{s}", .{ input.pkg, bin });
}

const Build = struct { cargo_package: []const u8, bin: []const u8, profile: []const u8, output_path: []const u8 };

fn buildCmd(ctx: *sr.Context, b: Build) sr.Error!Cmd {
    return (try rust.cargo(ctx, "build")).args(ctx, &.{ Arg.optOf("-p", .{ .lit = b.cargo_package }), Arg.optOf("--bin", .{ .lit = b.bin }), Arg.optOf("--profile", .{ .lit = b.profile }), rust.target_arg });
}

const copy_lines = sr.action.scriptLines(
    \\cp "$CARGO_TARGET_DIR/$TARGET/$PROFILE_DIR/$BINARY" "$OUT"
    \\chmod 755 "$OUT"
);

fn buildSteps(ctx: *sr.Context, b: Build) sr.Error![]const Step {
    const profile_dir = if (std.mem.eql(u8, b.profile, "dev")) "debug" else b.profile;
    return ctx.list(Step, &.{
        .{ .run = try buildCmd(ctx, b) },
        .{ .mkdir_parent = .{ .out = b.output_path } },
        .{ .script = .{ .lines = copy_lines, .vars = try ctx.list(sr.action.ScriptVar, &.{
            .{ .name = "PROFILE_DIR", .value = .{ .lit = profile_dir } },
            .{ .name = "BINARY", .value = .{ .lit = b.bin } },
            .{ .name = "OUT", .value = .{ .out = b.output_path } },
        }) } },
    });
}

const testing = sr.testing;

fn binInput(t: *testing.Fixture, attrs: []const struct { []const u8, sr.Value }) !sr.Input {
    return t.withAttrs(.{ .pkg = "libs/rust/greet", .name = "greet", .srcs = &.{"Cargo.toml"}, .src_artifact_ids = &.{4}, .deps = try t.ctx.list(sr.Dep, &.{ try rust.workspaceDep(&t.ctx, "//:cargo-workspace", 3), try rust.runtimeDep(&t.ctx) }) }, attrs);
}

fn expectBuilds(t: *testing.Fixture, input: sr.Input, cargo_target: rust.CargoTarget, b: Build) !void {
    const ctx = &t.ctx;
    const out = try t.run(@This(), input);
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    try std.testing.expectEqualDeep(try sr.action.render(ctx, try ctx.concat(Step, &.{ try rust.prelude(ctx, cargo_target, "zig-cc-runtime"), try buildSteps(ctx, b) }), .sandbox), a.argv);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{b.output_path}), a.outputs);
    try std.testing.expectEqualDeep(@as([]const sr.Provider, &.{try sr.exec.provider(ctx, .{ .path = b.output_path })}), out.providers[1..]);
}

test "builds the binary of the package for the host or a target" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try expectBuilds(&t, try binInput(&t, &.{}), .host, .{ .cargo_package = "greet", .bin = "greet", .profile = "release", .output_path = "dist/libs/rust/greet/greet" });
    try expectBuilds(&t, try binInput(&t, &.{
        .{ "package", testing.str("greet-cli") },
        .{ "bin", testing.str("hello") },
        .{ "profile", testing.str("dev") },
        .{ "target", testing.str("aarch64-unknown-linux-gnu") },
        .{ "output_path", testing.str("dist/hello") },
    }), .{ .triple = "aarch64-unknown-linux-gnu" }, .{ .cargo_package = "greet-cli", .bin = "hello", .profile = "dev", .output_path = "dist/hello" });
}

test "copies the binary from the profile's directory" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const script =
        \\set -eu
        \\'cargo_offline' 'build' '-p' 'greet-cli' '--bin' 'hello' '--profile' 'dev' '--target' "$TARGET"
        \\mkdir -p "$(dirname 'dist/hello')"
        \\PROFILE_DIR='debug'
        \\BINARY='hello'
        \\OUT='dist/hello'
        \\cp "$CARGO_TARGET_DIR/$TARGET/$PROFILE_DIR/$BINARY" "$OUT"
        \\chmod 755 "$OUT"
    ;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", script, "--" }), try sr.action.render(ctx, try buildSteps(ctx, .{ .cargo_package = "greet-cli", .bin = "hello", .profile = "dev", .output_path = "dist/hello" }), .sandbox));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"dist/b"}), try sr.action.outputs(ctx, try buildSteps(ctx, .{ .cargo_package = "p", .bin = "b", .profile = "release", .output_path = "dist/b" })));
}

test "names the attribute it rejects" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try binInput(&t, &.{.{ "bin", testing.str("") }}), "attributes 'bin' and 'profile' must not be empty");
    try t.expectFailure(@This(), try binInput(&t, &.{.{ "target", testing.str("x86_64-unknown-linux-musl") }}), "attribute 'target' must be one of x86_64-unknown-linux-gnu, aarch64-unknown-linux-gnu, x86_64-apple-darwin, aarch64-apple-darwin, got 'x86_64-unknown-linux-musl'");
}

test "copies the binary to the workspace and runs natively built binaries on the target" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try t.run(@This(), try binInput(&t, &.{}));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "rust", "zig" }), out.actions[0].toolchains);
    try std.testing.expectEqualDeep(@as([]const sr.StoreRequest, &.{.{ .role = "cargo_crates", .label = "//:cargo-workspace" }}), out.actions[0].stores);
    try std.testing.expectEqualDeep(try sr.action.render(ctx, &.{.{ .copy_to_workspace = &.{"dist/libs/rust/greet/greet"} }}, .workspace), out.run_spec.?.entrypoint);
    const cases = [_]struct { triple: ?[]const u8, exec: sr.Exec }{
        .{ .triple = null, .exec = .target },
        .{ .triple = "aarch64-apple-darwin", .exec = .target },
        .{ .triple = "x86_64-unknown-linux-gnu", .exec = .any },
    };
    for (cases) |c| {
        const input = if (c.triple) |triple| try binInput(&t, &.{.{ "target", testing.str(triple) }}) else try binInput(&t, &.{});
        const result = try t.run(@This(), input);
        try std.testing.expectEqual(c.exec, result.actions[0].exec);
        try std.testing.expectEqual(c.exec, result.run_spec.?.exec);
    }
}
