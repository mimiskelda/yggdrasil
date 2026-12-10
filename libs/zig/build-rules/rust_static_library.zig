const std = @import("std");
const sr = @import("sindri_rule");
const rust = sr.rust;
const Cmd = sr.cmd.Cmd;
const Arg = sr.cmd.Arg;
const Step = sr.action.Step;

pub const declared_providers = .{ "DefaultInfo", "RustStaticLibInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const target = try rust.target(ctx, input);
    const output_path = sr.attr.stringOr(input, "output_path", try defaultOutput(ctx, input));
    const option = sr.attr.stringOr(input, "zig_option", input.name);
    if (option.len == 0 or std.mem.indexOfScalar(u8, option, '=') != null) return ctx.fail("attribute 'zig_option' must be a zig build option name, got '{s}'", .{option});
    const runtime = try rust.zigCcRuntime(ctx, input);
    const deps = try rust.cargoDeps(ctx, input, .{ .build = "release" });
    const check = try rust.freshDepsCheck(ctx, input, try buildCmd(ctx, rust.packageName(input)));
    var out = try rust.cachedTarget(ctx, input, .{ .target = target, .runtime = runtime, .deps = deps, .steps = try ctx.concat(Step, &.{ check, try buildSteps(ctx, rust.packageName(input), output_path) }) });
    const info: rust.StaticLibInfo = .{ .archive = output_path, .option = option, .target = rust.tripleOrHost(target), .libraries = rust.linkLibraries(target) };
    out.providers = try ctx.concat(sr.Provider, &.{ out.providers, &.{try rust.staticLibProvider(ctx, info)} });
    return sr.target.onTargetIf(ctx, out, rust.native(target));
}

fn defaultOutput(ctx: *sr.Context, input: sr.Input) sr.Error![]const u8 {
    const dir = if (input.pkg.len == 0) "dist" else try ctx.print("dist/{s}", .{input.pkg});
    const name = try std.mem.replaceOwned(u8, ctx.arena, input.name, "-", "_");
    return ctx.print("{s}/lib{s}.a", .{ dir, name });
}

fn buildCmd(ctx: *sr.Context, cargo_package: []const u8) sr.Error!Cmd {
    return (try rust.cargo(ctx, "build")).args(ctx, &.{ Arg.optOf("-p", .{ .lit = cargo_package }), .{ .lit = "--lib" }, .{ .lit = "--release" }, rust.target_arg });
}

fn buildSteps(ctx: *sr.Context, cargo_package: []const u8, output_path: []const u8) sr.Error![]const Step {
    return ctx.list(Step, &.{
        .{ .run = try buildCmd(ctx, cargo_package) },
        .{ .mkdir_parent = .{ .out = output_path } },
        .{ .only_file = .{ .dir = "$CARGO_TARGET_DIR/$TARGET/release", .suffix = ".a", .dest = .{ .out = output_path } } },
    });
}

const testing = sr.testing;

fn libInput(t: *testing.Fixture, attrs: []const struct { []const u8, sr.Value }) !sr.Input {
    return t.withAttrs(.{ .pkg = "libs/rust/ffi-core", .name = "ffi-core", .srcs = &.{"Cargo.toml"}, .src_artifact_ids = &.{4}, .deps = try t.ctx.list(sr.Dep, &.{ try rust.workspaceDep(&t.ctx, "//:cargo-workspace", 3), try rust.runtimeDep(&t.ctx) }) }, attrs);
}

fn expectBuilds(t: *testing.Fixture, input: sr.Input, cargo_target: rust.CargoTarget, cargo_package: []const u8, info: rust.StaticLibInfo) !void {
    const ctx = &t.ctx;
    const out = try t.run(@This(), input);
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    try std.testing.expectEqualDeep(try sr.action.render(ctx, try ctx.concat(Step, &.{ try rust.prelude(ctx, cargo_target, "zig-cc-runtime"), try buildSteps(ctx, cargo_package, info.archive) }), .sandbox), a.argv);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{info.archive}), a.outputs);
    try std.testing.expectEqualDeep(@as([]const sr.Provider, &.{try rust.staticLibProvider(ctx, info)}), out.providers[1..]);
}

test "builds the package's static library and describes it for zig builds" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try expectBuilds(&t, try libInput(&t, &.{}), .host, "ffi-core", .{ .archive = "dist/libs/rust/ffi-core/libffi_core.a", .option = "ffi-core", .target = "", .libraries = &.{} });
    try expectBuilds(&t, try libInput(&t, &.{
        .{ "package", testing.str("ffi") },
        .{ "target", testing.str("x86_64-unknown-linux-gnu") },
        .{ "output_path", testing.str("dist/linux/libffi.a") },
        .{ "zig_option", testing.str("rust-ffi") },
    }), .{ .triple = "x86_64-unknown-linux-gnu" }, "ffi", .{ .archive = "dist/linux/libffi.a", .option = "rust-ffi", .target = "x86_64-unknown-linux-gnu", .libraries = &.{ "c", "unwind" } });
}

test "copies the only static library cargo built" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const script =
        \\set -eu
        \\'cargo_offline' 'build' '-p' 'ffi' '--lib' '--release' '--target' "$TARGET"
        \\mkdir -p "$(dirname 'dist/libffi.a')"
        \\sindri_only=
        \\for sindri_f in "$CARGO_TARGET_DIR/$TARGET/release"/*'.a'; do
        \\  [ -f "$sindri_f" ] || continue
        \\  [ -z "$sindri_only" ] || { printf 'more than one %s file in %s\n' '.a' "$CARGO_TARGET_DIR/$TARGET/release" >&2; exit 1; }
        \\  sindri_only="$sindri_f"
        \\done
        \\[ -n "$sindri_only" ] || { printf 'no %s file in %s\n' '.a' "$CARGO_TARGET_DIR/$TARGET/release" >&2; exit 1; }
        \\cp "$sindri_only" 'dist/libffi.a'
    ;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", script, "--" }), try sr.action.render(ctx, try buildSteps(ctx, "ffi", "dist/libffi.a"), .sandbox));
}

test "names the attribute it rejects" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try libInput(&t, &.{.{ "zig_option", testing.str("a=b") }}), "attribute 'zig_option' must be a zig build option name, got 'a=b'");
    try t.expectFailure(@This(), try libInput(&t, &.{.{ "zig_option", testing.str("") }}), "attribute 'zig_option' must be a zig build option name, got ''");
    try t.expectFailure(@This(), try libInput(&t, &.{.{ "target", testing.str("wasm32-unknown-unknown") }}), "attribute 'target' must be one of x86_64-unknown-linux-gnu, aarch64-unknown-linux-gnu, x86_64-apple-darwin, aarch64-apple-darwin, got 'wasm32-unknown-unknown'");
}

test "copies the archive to the workspace and runs natively built libraries on the target" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try t.run(@This(), try libInput(&t, &.{}));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "rust", "zig" }), out.actions[0].toolchains);
    try std.testing.expectEqualDeep(@as([]const sr.StoreRequest, &.{.{ .role = "cargo_crates", .label = "//:cargo-workspace" }}), out.actions[0].stores);
    try std.testing.expectEqualDeep(try sr.action.render(ctx, &.{.{ .copy_to_workspace = &.{"dist/libs/rust/ffi-core/libffi_core.a"} }}, .workspace), out.run_spec.?.entrypoint);
    const cases = [_]struct { triple: ?[]const u8, exec: sr.Exec }{
        .{ .triple = null, .exec = .target },
        .{ .triple = "x86_64-apple-darwin", .exec = .target },
        .{ .triple = "aarch64-unknown-linux-gnu", .exec = .any },
    };
    for (cases) |c| {
        const input = if (c.triple) |triple| try libInput(&t, &.{.{ "target", testing.str(triple) }}) else try libInput(&t, &.{});
        const result = try t.run(@This(), input);
        try std.testing.expectEqual(c.exec, result.actions[0].exec);
        try std.testing.expectEqual(c.exec, result.run_spec.?.exec);
    }
}
