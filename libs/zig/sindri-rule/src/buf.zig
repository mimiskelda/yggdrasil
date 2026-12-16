const std = @import("std");
const root = @import("root.zig");
const action = @import("action.zig");
const attr = @import("attr.zig");
const cmd_mod = @import("cmd.zig");
const target = @import("target.zig");
const Context = root.Context;
const Error = root.Error;
const Input = root.Input;
const Output = root.Output;
const Cmd = cmd_mod.Cmd;
const Arg = cmd_mod.Arg;
const Step = action.Step;

const scripts_mount = "rule_scripts";

pub const toolchains = [_][]const u8{"buf"};

pub const pass_through_env = [_][]const u8{ "PATH", "HOME", "TMPDIR", "TERM", "NO_COLOR", "XDG_CACHE_HOME", "BUF_*" };

pub const require_workspace: Step = .{ .require_files = .{ .files = &.{"buf.yaml"}, .hint = "add //:buf-workspace to this target's deps" } };

fn checkHeader(ctx: *Context, header: ?[]const u8) Error!void {
    const line = header orelse return;
    if (line.len == 0 or std.mem.indexOfAny(u8, line, "\n\r") != null) return ctx.fail("attribute 'header' must be one non-empty line", .{});
}

fn checkGenRoot(ctx: *Context, gen_root: ?[]const u8) Error!void {
    const dir = gen_root orelse return;
    if (!isWorkspaceDir(dir)) return ctx.fail("attribute 'gen_root' must be a workspace-relative directory such as \"gen\", without '.' or '..' segments: {s}", .{dir});
}

fn isWorkspaceDir(path: []const u8) bool {
    if (std.mem.indexOfScalar(u8, path, '\\') != null) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |c| if (c.len == 0 or std.mem.eql(u8, c, ".") or std.mem.eql(u8, c, "..")) return false;
    return true;
}

fn isName(name: []const u8, extra: []const u8) bool {
    if (name.len == 0 or !std.ascii.isLower(name[0])) return false;
    for (name[1..]) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and std.mem.indexOfScalar(u8, extra, c) == null) return false;
    return true;
}

fn isTree(spec: []const u8) bool {
    if (std.mem.endsWith(u8, spec, "/*")) return isName(spec[0 .. spec.len - 2], "_-");
    const eq = std.mem.indexOfScalar(u8, spec, '=') orelse return false;
    const slash = std.mem.indexOfScalar(u8, spec[0..eq], '/') orelse return false;
    return isName(spec[0..slash], "_-") and isName(spec[slash + 1 .. eq], "_-") and isName(spec[eq + 1 ..], "_");
}

pub fn pluginBinaries(ctx: *Context, input: Input) Error![]const []const u8 {
    const paths = try attr.optionalStringList(ctx, input, "plugin_binaries");
    for (paths) |path| if (!isWorkspaceDir(path)) return ctx.fail("attribute 'plugin_binaries' names workspace-relative files that deps build, without '.' or '..' segments: {s}", .{path});
    return paths;
}

fn optionalEq(ctx: *Context, c: Cmd, name: []const u8, value: ?[]const u8) Error!Cmd {
    return if (value) |v| c.optEq(ctx, name, v) else c;
}

pub fn generator(ctx: *Context, input: Input) Error!Cmd {
    const vendor = attr.string(input, "vendor");
    const build_plugins = try attr.optionalStringList(ctx, input, "build_plugins");
    var program: Cmd = undefined;
    var scope: []const u8 = undefined;
    var header: ?[]const u8 = undefined;
    var gen_root: ?[]const u8 = undefined;
    if (attr.string(input, "generator")) |path| {
        program = try Cmd.init("bun").input(ctx, path);
        scope = attr.stringOr(input, "scope", "");
        header = attr.string(input, "header");
        gen_root = attr.string(input, "gen_root");
    } else {
        program = try Cmd.init("bun").args(ctx, &.{.{ .toolchain_path = .{ .name = scripts_mount, .path = "buf-generate.ts" } }});
        scope = try attr.requiredString(ctx, input, "scope");
        header = try attr.requiredString(ctx, input, "header");
        gen_root = try attr.requiredString(ctx, input, "gen_root");
    }
    try checkHeader(ctx, header);
    try checkGenRoot(ctx, gen_root);
    var c = program;
    if (scope.len != 0) c = try c.opt(ctx, "--scope", scope);
    c = try optionalEq(ctx, c, "--header", header);
    c = try optionalEq(ctx, c, "--gen-root", gen_root);
    if (vendor) |dir| c = try c.args(ctx, &.{Arg.optOf("--vendor", .{ .in = try target.workspacePath(ctx, input, dir) })});
    for (build_plugins) |p| c = try c.opt(ctx, "--build-plugin", p);
    for (try attr.optionalStringList(ctx, input, "trees")) |tree| {
        if (!isTree(tree)) return ctx.fail("attribute 'trees' takes <lang>/<dir>=<rule> entries such as \"zig/proto=zig_library\" and <lang>/* entries such as \"go/*\": {s}", .{tree});
        c = try c.opt(ctx, "--tree", tree);
    }
    return c;
}

pub fn generatorToolchains(ctx: *Context, c: Cmd) Error![]const []const u8 {
    return cmd_mod.toolchainsOf(ctx, c.argsOf());
}

pub fn cachedTarget(ctx: *Context, input: Input, steps: []const Step) Error!Output {
    const act = try (try (try (try action.Action.init(0)
        .steps(ctx, &.{ .{ .scratch = &.{"HOME"} }, require_workspace }))
        .steps(ctx, steps))
        .toolchains(ctx, &toolchains))
        .build(ctx);
    const replay = try ctx.concat(Step, &.{ &.{.stop_unless_args}, steps });
    return target.cachedOutput(ctx, input, act, .{
        .entrypoint = try action.render(ctx, replay, .workspace),
        .pass_through_env = &pass_through_env,
        .input_depset = 1,
        .toolchains = &toolchains,
        .stops_without_args = action.stopsWithoutArgs(replay),
    });
}

const testing = @import("testing.zig");

test "cachedTarget runs the steps in the sandbox over buf.yaml and replays them in the workspace" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try cachedTarget(ctx, .{ .pkg = "proto", .name = "lint", .src_artifact_ids = &.{7} }, &.{.{ .run = try (try Cmd.init("buf").arg(ctx, "lint")).rest(ctx) }});
    const action_script = action.scriptLines(
        \\set -eu
        \\export TMPDIR=/tmp HOME="$PWD/.sindri-home"
        \\mkdir -p "$HOME"
        \\for sindri_f in 'buf.yaml'; do
        \\  [ -f "$sindri_f" ] || { printf 'missing input %s: %s\n' "$sindri_f" 'add //:buf-workspace to this target'\''s deps' >&2; exit 1; }
        \\done
        \\exec 'buf' 'lint' "$@"
    );
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const act = out.actions[0];
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", try std.mem.join(ctx.arena, "\n", action_script), "--" }), act.argv);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"buf"}), act.toolchains);
    try std.testing.expectEqual(@as(usize, 0), act.outputs.len);
    try std.testing.expectEqualDeep(@as([]const root.EnvVar, &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }}), act.env);
    const spec = out.run_spec.?;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n[ \"$#\" -gt 0 ] || exit 0\nexec 'buf' 'lint' \"$@\"", "--" }), spec.entrypoint);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"buf"}), spec.toolchains);
    try std.testing.expectEqual(@as(u64, 1), spec.input_depset);
    try std.testing.expectEqualDeep(@as([]const root.DepsetDecl, &.{ .{ .direct = &.{7} }, .{} }), out.depsets);
}

fn render(t: *testing.Fixture, input: Input, attrs: []const struct { []const u8, std.json.Value }) ![]const []const u8 {
    return (try generator(&t.ctx, try t.withAttrs(input, attrs))).render(&t.ctx);
}

fn expectRenderError(t: *testing.Fixture, attrs: []const struct { []const u8, std.json.Value }, message: []const u8) !void {
    try std.testing.expectError(error.RuleFailed, render(t, .{ .pkg = "proto" }, attrs));
    try std.testing.expectEqualStrings(message, t.ctx.message);
}

test "generator renders the packaged or the workspace generator with the layout options" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const proto: Input = .{ .pkg = "proto" };
    const scope = .{ "scope", testing.str("acme") };
    const header = .{ "header", testing.str("Generated. DO NOT EDIT.") };
    const gen = .{ "gen_root", testing.str("gen") };
    const packaged = [_][]const u8{ "bun", "$SINDRI_TOOLCHAIN_RULE_SCRIPTS/buf-generate.ts", "--scope", "acme", "--header=Generated. DO NOT EDIT.", "--gen-root=gen" };
    try std.testing.expectEqualDeep(@as([]const []const u8, &packaged), try render(&t, proto, &.{ scope, header, gen }));
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &(packaged ++ .{ "--vendor", "proto/vendor", "--build-plugin", "@acme/a", "--build-plugin", "@acme/b" })),
        try render(&t, proto, &.{ scope, header, gen, .{ "vendor", testing.str("vendor") }, .{ "build_plugins", try t.strs(&.{ "@acme/a", "@acme/b" }) } }),
    );
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &(packaged ++ .{ "--tree", "zig/proto=zig_library", "--tree", "docs/api-v1=filegroup", "--tree", "go/*" })),
        try render(&t, proto, &.{ scope, header, gen, .{ "trees", try t.strs(&.{ "zig/proto=zig_library", "docs/api-v1=filegroup", "go/*" }) } }),
    );
    for ([_][]const u8{ "zig/proto", "zig=zig_library", "zig/a/b=filegroup", "../x=filegroup", "zig/proto=zig-library", "Zig/proto=filegroup", "go/*=filegroup", "*/*", "go/*-proto", "/*" }) |bad| {
        try expectRenderError(&t, &.{ scope, header, gen, .{ "trees", try t.strs(&.{bad}) } }, try t.ctx.print("attribute 'trees' takes <lang>/<dir>=<rule> entries such as \"zig/proto=zig_library\" and <lang>/* entries such as \"go/*\": {s}", .{bad}));
    }
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"tools/gen/bin/protoc-gen-zig"}), try pluginBinaries(&t.ctx, try t.withAttrs(proto, &.{.{ "plugin_binaries", try t.strs(&.{"tools/gen/bin/protoc-gen-zig"}) }})));
    try std.testing.expectError(error.RuleFailed, pluginBinaries(&t.ctx, try t.withAttrs(proto, &.{.{ "plugin_binaries", try t.strs(&.{"../protoc-gen-zig"}) }})));
    try expectRenderError(&t, &.{}, "missing required string attribute 'scope'");
    try expectRenderError(&t, &.{scope}, "missing required string attribute 'header'");
    try expectRenderError(&t, &.{ scope, header, .{ "gen_root", testing.str("gen/./ts") } }, "attribute 'gen_root' must be a workspace-relative directory such as \"gen\", without '.' or '..' segments: gen/./ts");
    _ = try render(&t, proto, &.{ scope, header, .{ "gen_root", testing.str("out/gen") } });
    try expectRenderError(&t, &.{ scope, header, .{ "gen_root", testing.str("") } }, "attribute 'gen_root' must be a workspace-relative directory such as \"gen\", without '.' or '..' segments: ");
    try expectRenderError(&t, &.{ scope, .{ "header", testing.str("one\ntwo") }, gen }, "attribute 'header' must be one non-empty line");
    try expectRenderError(&t, &.{ scope, .{ "header", testing.str("") }, gen }, "attribute 'header' must be one non-empty line");
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "bun", "tools/gen.ts", "--header=-- made --" }), try render(&t, proto, &.{ .{ "generator", testing.str("tools/gen.ts") }, .{ "header", testing.str("-- made --") } }));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "bun", "tools/gen.ts" }), try render(&t, proto, &.{.{ "generator", testing.str("tools/gen.ts") }}));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"rule_scripts"}), try generatorToolchains(&t.ctx, try generator(&t.ctx, try t.withAttrs(.{}, &.{ scope, header, gen }))));
    try std.testing.expectEqual(@as(usize, 0), (try generatorToolchains(&t.ctx, try generator(&t.ctx, try t.withAttrs(.{}, &.{.{ "generator", testing.str("g.ts") }})))).len);
}
