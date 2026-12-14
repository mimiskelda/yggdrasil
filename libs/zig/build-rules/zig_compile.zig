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
    const zig_target = attr.stringOr(input, "target", "");
    const links = try sr.rust.zigLinks(ctx, input);
    if (binary.len == 0) return ctx.fail("attribute 'binary' must name the installed executable", .{});
    const link_args = try ctx.arena.alloc(Arg, links.len);
    for (links, link_args) |l, *a| a.* = Arg.optEqOf(try ctx.print("-D{s}", .{l.option}), .{ .in = l.archive });
    const flag_args = try ctx.arena.alloc(Arg, flags.len);
    for (flags, flag_args) |f, *a| a.* = .{ .lit = f };
    var build = try (try Cmd.init("zig").arg(ctx, "build")).optEq(ctx, "-Doptimize", optimize);
    if (zig_target.len != 0) return targeted(ctx, input, .{ .build = build, .zig_target = zig_target, .flags = flags, .flag_args = flag_args, .link_args = link_args, .binary = binary, .output_path = output_path });
    build = try build.args(ctx, &.{Arg.optOf("--prefix", .{ .env = "PREFIX" })});
    build = try (try (try build.args(ctx, link_args)).args(ctx, flag_args)).rest(ctx);
    const out = try sr.toolchain.runTarget(ctx, input, "zig", try steps(ctx, build.inDir(input.pkg), binary, output_path));
    return sr.exec.addProvider(ctx, try sr.target.onTargetIf(ctx, out, sr.zig.nativeFlags(flags)), .{ .path = output_path });
}

const Targeted = struct {
    build: Cmd,
    zig_target: []const u8,
    flags: []const []const u8,
    flag_args: []const Arg,
    link_args: []const Arg,
    binary: []const u8,
    output_path: []const u8,
};

fn targeted(ctx: *sr.Context, input: sr.Input, t: Targeted) sr.Error!sr.Output {
    for (t.flags) |f| {
        if (std.mem.startsWith(u8, f, "-Dtarget=")) return ctx.fail("attribute 'target' sets -Dtarget; drop '{s}' from 'flags'", .{f});
    }
    if (!hasNoSpace(t.zig_target)) return ctx.fail("attribute 'target' must be a Zig target such as 'aarch64-macos', got '{s}'", .{t.zig_target});
    var build = try t.build.optEq(ctx, "-Dtarget", t.zig_target);
    if (!setsCpu(t.flags)) build = try build.optEq(ctx, "-Dcpu", "baseline");
    build = try build.args(ctx, &.{Arg.optOf("--prefix", .{ .env = "PREFIX" })});
    build = try (try (try build.args(ctx, t.link_args)).args(ctx, try sr.zig.prefixArgs(ctx, input))).args(ctx, t.flag_args);
    const all = try ctx.concat(Step, &.{
        try sr.zig.prelude(ctx, try sr.zig.seeds(ctx, input)),
        &.{.{ .run = try sr.zig.fetch(ctx, input.pkg) }},
        try steps(ctx, build.inDir(input.pkg), t.binary, t.output_path),
    });
    var a = try (try sr.action.Action.init(0).steps(ctx, all)).toolchains(ctx, &.{"zig"});
    a = try a.env(ctx, sr.zig.debug_tools.key, sr.zig.debug_tools.value);
    const out = try sr.rust.cachedOutput(ctx, input, try a.build(ctx));
    return sr.exec.addProvider(ctx, try sr.target.onTargetIf(ctx, out, hostSpecific(t.zig_target, t.flags)), .{ .path = t.output_path });
}

fn hasNoSpace(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, " \t\n") == null;
}

fn setsCpu(flags: []const []const u8) bool {
    for (flags) |f| {
        if (std.mem.startsWith(u8, f, "-Dcpu=")) return true;
    }
    return false;
}

fn hostSpecific(zig_target: []const u8, flags: []const []const u8) bool {
    var parts = std.mem.splitScalar(u8, zig_target, '-');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "native")) return true;
    }
    for (flags) |f| {
        if (std.mem.eql(u8, f, "-Dcpu=native")) return true;
    }
    return false;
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

const target_lines = sr.action.scriptLines(
    \\set -eu
    \\export TMPDIR=/tmp HOME="$PWD/.sindri-home" ZIG_GLOBAL_CACHE_DIR="$PWD/.sindri-zig-cache"
    \\mkdir -p "$HOME" "$ZIG_GLOBAL_CACHE_DIR"
    \\mkdir -p "$ZIG_GLOBAL_CACHE_DIR"
    \\tar -xf 'libs/zig/curl/zig-cache.tar.xz' -C "$ZIG_GLOBAL_CACHE_DIR"
    \\(cd 'apps/app' && 'zig' 'build' '--fetch')
    \\PREFIX="$(mktemp -d "${TMPDIR:-/tmp}/sindri.XXXXXX")"
    \\trap 'rm -rf "$PREFIX"' EXIT
    \\(cd 'apps/app' && 'zig' 'build' '-Doptimize=ReleaseSafe' '-Dtarget=aarch64-macos.15.0' '-Dcpu=baseline' '--prefix' "$PREFIX" '-Dcurl-prebuilt=../../libs/zig/curl/c-libs' '-Dstrip=true')
    \\mkdir -p "$(dirname 'dist/app-darwin-arm64')"
    \\BIN='app'
    \\OUT='dist/app-darwin-arm64'
    \\rm -f "$OUT"
    \\cp "$PREFIX/bin/$BIN" "$OUT"
    \\chmod 755 "$OUT"
);

fn targetedInput(t: *testing.Fixture, zig_target: []const u8, flags: []const []const u8) !sr.Input {
    const ctx = &t.ctx;
    const deps = try ctx.list(sr.Dep, &.{
        .{ .label = "//libs/zig/curl:c-libs", .providers = try ctx.list(sr.Provider, &.{ try sr.target.defaultInfo(ctx, 3), try sr.zig.prefixInfo(ctx, "curl-prebuilt", "libs/zig/curl/c-libs") }) },
        .{ .label = "//libs/zig/curl:zig-cache", .providers = try ctx.list(sr.Provider, &.{ try sr.target.defaultInfo(ctx, 4), try sr.zig.cacheInfo(ctx, "libs/zig/curl/zig-cache.tar.xz") }) },
    });
    return t.withAttrs(.{ .pkg = "apps/app", .name = "app-darwin-arm64", .srcs = &.{"build.zig"}, .src_artifact_ids = &.{2}, .deps = deps }, &.{
        .{ "output_path", testing.str("dist/app-darwin-arm64") },
        .{ "binary", testing.str("app") },
        .{ "optimize", testing.str("ReleaseSafe") },
        .{ "target", testing.str(zig_target) },
        .{ "flags", try t.strs(flags) },
    });
}

test "zig_compile with a target builds in a cached action any host can run" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try t.run(@This(), try targetedInput(&t, "aarch64-macos.15.0", &.{"-Dstrip=true"}));
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    try std.testing.expectEqualDeep(try ctx.list([]const u8, &.{ "/bin/sh", "-c", try std.mem.join(ctx.arena, "\n", target_lines), "--" }), a.argv);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"dist/app-darwin-arm64"}), a.outputs);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"zig"}), a.toolchains);
    try std.testing.expectEqual(sr.Exec.any, a.exec);
    try std.testing.expectEqual(sr.Exec.any, out.run_spec.?.exec);
    try std.testing.expectEqualDeep(try sr.action.render(ctx, &.{.{ .copy_to_workspace = &.{"dist/app-darwin-arm64"} }}, .workspace), out.run_spec.?.entrypoint);
    try std.testing.expectEqualDeep(try sr.exec.provider(ctx, .{ .path = "dist/app-darwin-arm64" }), out.providers[out.providers.len - 1]);
}

test "zig_compile keys each target's action on its target" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const targets = [_][]const u8{ "x86_64-linux-musl", "aarch64-linux-musl", "aarch64-macos.15.0" };
    var argvs: [targets.len][]const []const u8 = undefined;
    for (targets, &argvs) |zig_target, *argv| {
        const out = try t.run(@This(), try targetedInput(&t, zig_target, &.{}));
        try std.testing.expectEqual(sr.Exec.any, out.actions[0].exec);
        argv.* = out.actions[0].argv;
        const flag = try ctx.print("'-Dtarget={s}'", .{zig_target});
        try std.testing.expect(std.mem.indexOf(u8, argv.*[2], flag) != null);
    }
    for (argvs, 0..) |x, i| {
        for (argvs[i + 1 ..]) |y| try std.testing.expect(!std.mem.eql(u8, x[2], y[2]));
    }
}

test "zig_compile with a target keeps a cpu from flags and stays on the host for a native target" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const generic = try t.run(@This(), try targetedInput(&t, "x86_64-linux-gnu.2.31", &.{"-Dcpu=x86_64_v3"}));
    try std.testing.expect(std.mem.indexOf(u8, generic.actions[0].argv[2], "'-Dcpu=baseline'") == null);
    try std.testing.expect(std.mem.indexOf(u8, generic.actions[0].argv[2], "'-Dcpu=x86_64_v3'") != null);
    const cases = [_]struct { []const u8, []const []const u8, sr.Exec }{
        .{ "aarch64-linux-gnu", &.{}, .any },
        .{ "native-linux-musl", &.{}, .target },
        .{ "x86_64-linux-musl", &.{"-Dcpu=native"}, .target },
    };
    for (cases) |c| {
        const out = try t.run(@This(), try targetedInput(&t, c[0], c[1]));
        try std.testing.expectEqual(c[2], out.actions[0].exec);
        try std.testing.expectEqual(c[2], out.run_spec.?.exec);
    }
}

test "zig_compile with a target rejects a -Dtarget flag or a malformed target" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try targetedInput(&t, "aarch64-macos", &.{"-Dtarget=x86_64-linux"}), "attribute 'target' sets -Dtarget; drop '-Dtarget=x86_64-linux' from 'flags'");
    try t.expectFailure(@This(), try targetedInput(&t, "aarch64 macos", &.{}), "attribute 'target' must be a Zig target such as 'aarch64-macos', got 'aarch64 macos'");
}
