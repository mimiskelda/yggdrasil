const std = @import("std");
const sr = @import("sindri_rule");
const attr = sr.attr;
const Cmd = sr.cmd.Cmd;
const Arg = sr.cmd.Arg;
const Step = sr.action.Step;

pub const declared_providers = .{ "DefaultInfo", "ExecutableInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const output_path = try attr.requiredString(ctx, input, "output_path");
    const binary = attr.stringOr(input, "binary", basename(output_path));
    const optimize = attr.stringOr(input, "optimize", "ReleaseFast");
    const flags = try attr.optionalStringList(ctx, input, "flags");
    const links = try sr.rust.zigLinks(ctx, input);
    if (binary.len == 0) return ctx.fail("attribute 'binary' must name the installed executable", .{});
    const link_args = try ctx.arena.alloc(Arg, links.len);
    for (links, link_args) |l, *a| a.* = Arg.optEqOf(try ctx.print("-D{s}", .{l.option}), .{ .in = l.archive });
    const flag_args = try ctx.arena.alloc(Arg, flags.len);
    for (flags, flag_args) |f, *a| a.* = .{ .lit = f };
    var build = try (try Cmd.init("zig").arg(ctx, "build")).optEq(ctx, "-Doptimize", optimize);
    build = try build.args(ctx, &.{Arg.optOf("--prefix", .{ .env = "PREFIX" })});
    build = try (try (try build.args(ctx, link_args)).args(ctx, flag_args)).rest(ctx);
    const out = try sr.toolchain.runTarget(ctx, input, "zig", try steps(ctx, build.inDir(input.pkg), binary, output_path));
    return sr.exec.addProvider(ctx, try sr.target.onTargetIf(ctx, out, sr.zig.nativeFlags(flags)), .{ .path = output_path });
}

fn basename(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

fn steps(ctx: *sr.Context, build: Cmd, binary: []const u8, output_path: []const u8) sr.Error![]const Step {
    return ctx.list(Step, &.{
        .{ .temp_dir = "PREFIX" },
        .{ .run = build },
        .{ .mkdir_parent = .{ .out = output_path } },
        .{ .script = .{
            .lines = &.{ "rm -f \"$OUT\"", "cp \"$PREFIX/bin/$BIN\" \"$OUT\"", "chmod 755 \"$OUT\"" },
            .vars = try ctx.list(sr.action.ScriptVar, &.{ .{ .name = "BIN", .value = .{ .lit = binary } }, .{ .name = "OUT", .value = .{ .out = output_path } } }),
        } },
    });
}

const testing = sr.testing;

fn native(t: *testing.Fixture, attrs: []const struct { []const u8, sr.Value }) !sr.Input {
    return t.withAttrs(.{ .pkg = "apps/sindri" }, attrs);
}

fn required(t: *testing.Fixture, more: []const struct { []const u8, sr.Value }) !sr.Input {
    return native(t, try t.ctx.concat(struct { []const u8, sr.Value }, &.{ &.{.{ "output_path", testing.str("dist/sindri") }}, more }));
}

fn entrypointOf(t: *testing.Fixture, input: sr.Input) ![]const []const u8 {
    return (try t.run(@This(), input)).run_spec.?.entrypoint;
}

const compile_lines = sr.action.scriptLines(
    \\set -eu
    \\cd "$SINDRI_WORKSPACE_ROOT"
    \\PREFIX="$(mktemp -d "${TMPDIR:-/tmp}/sindri.XXXXXX")"
    \\trap 'rm -rf "$PREFIX"' EXIT
    \\(cd 'apps/sindri' && 'zig' 'build' '-Doptimize=ReleaseFast' '--prefix' "$PREFIX" "$@")
    \\mkdir -p "$(dirname 'dist/sindri')"
    \\BIN='sindri'
    \\OUT='dist/sindri'
    \\rm -f "$OUT"
    \\cp "$PREFIX/bin/$BIN" "$OUT"
    \\chmod 755 "$OUT"
);

test "zig_compile builds into a temporary prefix and copies the binary" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const want = try t.ctx.list([]const u8, &.{ "/bin/sh", "-c", try std.mem.join(t.ctx.arena, "\n", compile_lines), "--" });
    try std.testing.expectEqualDeep(want, try entrypointOf(&t, try required(&t, &.{})));
}

test "zig_compile passes the binary, optimize mode, Rust archives and flags" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const rust_lib: sr.Dep = .{ .label = "//libs/rust/ffi:ffi", .providers = try ctx.list(sr.Provider, &.{ try sr.target.defaultInfo(ctx, 2), try sr.rust.staticLibProvider(ctx, .{ .archive = "dist/libffi.a", .option = "rust-ffi", .target = "", .libraries = &.{} }) }) };
    var input = try required(&t, &.{
        .{ "binary", testing.str("sindri-cli") },
        .{ "optimize", testing.str("ReleaseSmall") },
        .{ "flags", try t.strs(&.{"-Dwasmtime-link=static"}) },
    });
    input.deps = &.{rust_lib};
    const build = (try Cmd.init("zig").args(ctx, &.{ .{ .lit = "build" }, .{ .lit = "-Doptimize=ReleaseSmall" }, .{ .lit = "--prefix" }, .{ .env = "PREFIX" }, .{ .lit = "-Drust-ffi=../../dist/libffi.a" }, .{ .lit = "-Dwasmtime-link=static" }, .rest })).inDir("apps/sindri");
    try std.testing.expectEqualDeep(try sr.action.render(ctx, try steps(ctx, build, "sindri-cli", "dist/sindri"), .workspace), try entrypointOf(&t, input));
}

test "zig_compile in the root package builds in the workspace root" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const build = try Cmd.init("zig").args(ctx, &.{ .{ .lit = "build" }, .{ .lit = "-Doptimize=ReleaseFast" }, .{ .lit = "--prefix" }, .{ .env = "PREFIX" }, .rest });
    const input = try t.withAttrs(.{}, &.{.{ "output_path", testing.str("app") }});
    try std.testing.expectEqualDeep(try sr.action.render(ctx, try steps(ctx, build, "app", "app"), .workspace), try entrypointOf(&t, input));
}

test "zig_compile rejects missing or malformed attributes" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try native(&t, &.{}), "missing required string attribute 'output_path'");
    try t.expectFailure(@This(), try native(&t, &.{.{ "output_path", testing.str("dist/") }}), "attribute 'binary' must name the installed executable");
    try t.expectFailure(@This(), try required(&t, &.{.{ "flags", .{ .bool = true } }}), "attribute 'flags' must be a string or a list of strings");
}

test "zig_compile takes srcs and deps as inputs and provides the executable" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    var input = try required(&t, &.{});
    input.src_artifact_ids = &.{4};
    input.srcs = &.{"build.zig"};
    input.deps = &.{.{ .label = "//libs/zig/kdl:lib", .providers = try ctx.list(sr.Provider, &.{try sr.target.defaultInfo(ctx, 6)}) }};
    const out = try t.run(@This(), input);
    try std.testing.expectEqualDeep(@as([]const sr.DepsetDecl, &.{.{ .direct = &.{4}, .transitive = &.{6} }}), out.depsets);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"zig"}), out.run_spec.?.toolchains);
    try std.testing.expectEqualDeep(try sr.exec.provider(ctx, .{ .path = "dist/sindri" }), out.providers[out.providers.len - 1]);
}

test "zig_compile runs on the target unless a flag names another OS" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const cases = [_]struct { []const []const u8, sr.Exec }{
        .{ &.{}, .target },
        .{ &.{ "-Dcpu=baseline", "-Dtarget=aarch64-macos.15.0" }, .target },
        .{ &.{ "-Dcpu=baseline", "-Dtarget=x86_64-linux-gnu.2.31" }, .any },
        .{ &.{"-Dtarget=native-linux"}, .target },
    };
    for (cases) |c| {
        const extra: []const struct { []const u8, sr.Value } = if (c[0].len == 0) &.{} else &.{.{ "flags", try t.strs(c[0]) }};
        const out = try t.run(@This(), try required(&t, extra));
        try std.testing.expectEqual(@as(usize, 0), out.actions.len);
        try std.testing.expectEqual(c[1], out.run_spec.?.exec);
    }
}
