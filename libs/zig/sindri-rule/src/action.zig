const std = @import("std");
const root = @import("root.zig");
const cmd_mod = @import("cmd.zig");
const target = @import("target.zig");
const Context = root.Context;
const Error = root.Error;
const EnvVar = root.EnvVar;
const Cmd = cmd_mod.Cmd;
const Arg = cmd_mod.Arg;

pub const Place = cmd_mod.Place;

pub const ScriptVar = struct { name: []const u8, value: Arg };

pub const Step = union(enum) {
    run: Cmd,
    run_each: struct { cmd: Cmd, items: []const Arg },
    run_to: struct { cmd: Cmd, dest: Arg },
    run_to_stderr: Cmd,
    scratch: []const []const u8,
    temp_dir: []const u8,
    require_files: struct { files: []const []const u8, hint: []const u8 },
    bun_offline_install,
    untar: struct { archive: Arg, dir: []const u8 },
    tar: struct { dir: []const u8, archive: Arg },
    mkdir_parent: Arg,
    copy: struct { src: Arg, dest: Arg },
    only_file: struct { dir: []const u8, suffix: []const u8, dest: Arg },
    copy_to_workspace: []const []const u8,
    stop_unless_args,
    script: struct { lines: []const []const u8, vars: []const ScriptVar = &.{} },

    fn own(self: Step, ctx: *Context) Error!Step {
        var s = self;
        switch (s) {
            .run_each => |*p| p.items = try ctx.list(Arg, p.items),
            .scratch, .copy_to_workspace => |*p| p.* = try ctx.list([]const u8, p.*),
            .require_files => |*p| p.files = try ctx.list([]const u8, p.files),
            .script => |*p| {
                p.lines = try ctx.list([]const u8, p.lines);
                p.vars = try ctx.list(ScriptVar, p.vars);
            },
            else => {},
        }
        return s;
    }
};

const default_env = [_]EnvVar{.{ .key = "PATH", .value = "/usr/bin:/bin" }};

pub const Action = struct {
    input_depset: u64,
    step_list: []const Step = &.{},
    toolchain_list: []const []const u8 = &.{},
    store_list: []const root.StoreRequest = &.{},
    env_vars: []const EnvVar = &default_env,
    extra: []const []const u8 = &.{},
    exec: root.Exec = .any,

    pub fn init(input_depset: u64) Action {
        return .{ .input_depset = input_depset };
    }

    pub fn onTarget(self: Action) Action {
        var out = self;
        out.exec = .target;
        return out;
    }

    pub fn step(self: Action, ctx: *Context, s: Step) Error!Action {
        return self.steps(ctx, &.{s});
    }

    pub fn steps(self: Action, ctx: *Context, list: []const Step) Error!Action {
        const owned = try ctx.arena.alloc(Step, list.len);
        for (list, owned) |s, *o| o.* = try s.own(ctx);
        var out = self;
        out.step_list = try ctx.concat(Step, &.{ self.step_list, owned });
        return out;
    }

    pub fn run(self: Action, ctx: *Context, c: Cmd) Error!Action {
        return self.steps(ctx, &.{.{ .run = c }});
    }

    pub fn toolchains(self: Action, ctx: *Context, names: []const []const u8) Error!Action {
        var out = self;
        out.toolchain_list = try ctx.concat([]const u8, &.{ self.toolchain_list, names });
        return out;
    }

    pub fn stores(self: Action, ctx: *Context, requests: []const root.StoreRequest) Error!Action {
        var out = self;
        out.store_list = try ctx.concat(root.StoreRequest, &.{ self.store_list, requests });
        return out;
    }

    pub fn env(self: Action, ctx: *Context, key: []const u8, value: []const u8) Error!Action {
        var vars: std.ArrayList(EnvVar) = .empty;
        for (self.env_vars) |e| if (!std.mem.eql(u8, e.key, key)) try vars.append(ctx.arena, e);
        try vars.append(ctx.arena, .{ .key = key, .value = value });
        var out = self;
        out.env_vars = vars.items;
        return out;
    }

    pub fn extraOutputs(self: Action, ctx: *Context, paths: []const []const u8) Error!Action {
        var out = self;
        out.extra = try ctx.concat([]const u8, &.{ self.extra, paths });
        return out;
    }

    pub fn build(self: Action, ctx: *Context) Error!root.Action {
        return .{
            .argv = try render(ctx, self.step_list, .sandbox),
            .env = self.env_vars,
            .input_depset = self.input_depset,
            .outputs = try target.dedup(ctx, try ctx.concat([]const u8, &.{ try outputs(ctx, self.step_list), self.extra })),
            .platform_properties = &.{},
            .toolchains = self.toolchain_list,
            .stores = self.store_list,
            .exec = self.exec,
        };
    }
};

pub fn scriptLines(comptime text: []const u8) []const []const u8 {
    return &ScriptLines(text).items;
}

fn ScriptLines(comptime text: []const u8) type {
    return struct {
        const items = blk: {
            @setEvalBranchQuota(100 * text.len + 1000);
            var out: [std.mem.count(u8, text, "\n") + 1][]const u8 = undefined;
            var it = std.mem.splitScalar(u8, text, '\n');
            for (&out) |*line| line.* = it.next().?;
            const final = out;
            break :blk final;
        };
    };
}

pub fn outputs(ctx: *Context, list: []const Step) Error![]const []const u8 {
    var all: std.ArrayList(Arg) = .empty;
    for (list) |s| try appendStepArgs(ctx, s, &all);
    return target.dedup(ctx, try cmd_mod.outputsOf(ctx, all.items));
}

pub fn stopsWithoutArgs(list: []const Step) bool {
    return list.len > 0 and list[0] == .stop_unless_args;
}

pub fn render(ctx: *Context, list: []const Step, place: Place) Error![]const []const u8 {
    if (list.len == 1 and list[0] == .run) {
        if (try list[0].run.direct(ctx, place)) |argv| return argv;
    }
    return ctx.list([]const u8, &.{ "/bin/sh", "-c", try script(ctx, list, place), "--" });
}

fn script(ctx: *Context, list: []const Step, place: Place) Error![]const u8 {
    const root_dir = if (place == .sandbox) "$PWD" else "$SINDRI_WORKSPACE_ROOT";
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.append(ctx.arena, "set -eu");
    if (place == .workspace) {
        for (list) |s| if (s == .copy_to_workspace) {
            try lines.append(ctx.arena, "SINDRI_OUTPUTS=\"$PWD\"");
            break;
        };
        try lines.append(ctx.arena, "cd \"$SINDRI_WORKSPACE_ROOT\"");
    }
    var body = list;
    var last: ?[]const u8 = null;
    if (list.len > 0 and list[list.len - 1] == .run and !anyKeepsShell(list)) {
        body = list[0 .. list.len - 1];
        last = try list[list.len - 1].run.execLine(ctx);
    }
    var temps: std.ArrayList([]const u8) = .empty;
    for (body) |s| {
        if (s == .temp_dir) {
            const v = s.temp_dir;
            try temps.append(ctx.arena, v);
            const quoted = try ctx.arena.alloc([]const u8, temps.items.len);
            for (temps.items, quoted) |t, *q| q.* = try ctx.print("\"${s}\"", .{t});
            try lines.append(ctx.arena, try ctx.print("{s}=\"$(mktemp -d \"${{TMPDIR:-/tmp}}/sindri.XXXXXX\")\"", .{v}));
            try lines.append(ctx.arena, try ctx.print("trap 'rm -rf {s}' EXIT", .{try std.mem.join(ctx.arena, " ", quoted)}));
        } else try appendLines(ctx, s, place, root_dir, &lines);
    }
    if (last) |l| try lines.append(ctx.arena, l);
    return std.mem.join(ctx.arena, "\n", lines.items);
}

fn anyKeepsShell(list: []const Step) bool {
    for (list) |s| switch (s) {
        .temp_dir, .script => return true,
        else => {},
    };
    return false;
}

fn appendLines(ctx: *Context, s: Step, place: Place, root_dir: []const u8, lines: *std.ArrayList([]const u8)) Error!void {
    const a = ctx.arena;
    switch (s) {
        .run => |c| try lines.append(a, try c.shellLine(ctx)),
        .run_each => |p| {
            const each = try p.cmd.args(ctx, &.{.{ .env = "sindri_each" }});
            const name = try cmd_mod.shellQuote(ctx, try std.mem.join(a, " ", try p.cmd.render(ctx)));
            try lines.appendSlice(a, &.{
                "sindri_status=0",
                try ctx.print("for sindri_each in {s}; do", .{try p.cmd.shellWords(ctx, p.items)}),
                try ctx.print("  {s} || {{ printf '%s failed for %s\\n' {s} \"$sindri_each\" >&2; sindri_status=1; }}", .{ try each.shellLine(ctx), name }),
                "done",
                "[ \"$sindri_status\" -eq 0 ] || exit \"$sindri_status\"",
            });
        },
        .run_to => |p| try lines.append(a, try ctx.print("{s} >{s}", .{ try p.cmd.shellLine(ctx), try cmd_mod.shellWord(ctx, p.dest) })),
        .run_to_stderr => |c| try lines.append(a, try ctx.print("{s} >&2", .{try c.shellLine(ctx)})),
        .scratch => |vars| {
            var exports: std.ArrayList([]const u8) = .empty;
            var dirs: std.ArrayList([]const u8) = .empty;
            try exports.append(a, "export TMPDIR=/tmp");
            try dirs.append(a, "mkdir -p");
            for (vars) |v| {
                try exports.append(a, try ctx.print("{s}=\"{s}/{s}\"", .{ v, root_dir, try scratchDir(ctx, v) }));
                try dirs.append(a, try ctx.print("\"${s}\"", .{v}));
            }
            try lines.append(a, try std.mem.join(a, " ", exports.items));
            try lines.append(a, try std.mem.join(a, " ", dirs.items));
        },
        .temp_dir => {},
        .require_files => |p| {
            const quoted = try a.alloc([]const u8, p.files.len);
            for (p.files, quoted) |f, *q| q.* = try cmd_mod.shellQuote(ctx, f);
            try lines.appendSlice(a, &.{
                try ctx.print("for sindri_f in {s}; do", .{try std.mem.join(a, " ", quoted)}),
                try ctx.print("  [ -f \"$sindri_f\" ] || {{ printf 'missing input %s: %s\\n' \"$sindri_f\" {s} >&2; exit 1; }}", .{try cmd_mod.shellQuote(ctx, p.hint)}),
                "done",
            });
        },
        .bun_offline_install => try lines.appendSlice(a, &.{
            try ctx.print("BUN_CACHE=\"{s}/.sindri-bun-cache\"", .{root_dir}),
            "mkdir -p \"$BUN_CACHE\"",
            "link_packages() { [ -e \"$1\" ] || return 0; ln -s \"$@\" \"$BUN_CACHE/\"; }",
            "link_packages \"$(cd \"$SINDRI_TOOLCHAIN_BUN_PACKAGES\" && pwd)\"/*",
            "bun install --frozen-lockfile --offline --cache-dir \"$BUN_CACHE\"",
        }),
        .untar => |p| try lines.appendSlice(a, &.{
            try ctx.print("mkdir -p \"{s}\"", .{p.dir}),
            try ctx.print("tar -xf {s} -C \"{s}\"", .{ try cmd_mod.shellWord(ctx, p.archive), p.dir }),
        }),
        .tar => |p| {
            const dest = try cmd_mod.shellWord(ctx, p.archive);
            try lines.appendSlice(a, &.{
                try ctx.print("mkdir -p \"$(dirname {s})\"", .{dest}),
                try ctx.print("tar -c{s}f {s} -C \"{s}\" .", .{ compression(p.archive), dest, p.dir }),
            });
        },
        .mkdir_parent => |path| try lines.append(a, try ctx.print("mkdir -p \"$(dirname {s})\"", .{try cmd_mod.shellWord(ctx, path)})),
        .copy => |p| try lines.append(a, try ctx.print("cp {s} {s}", .{ try cmd_mod.shellWord(ctx, p.src), try cmd_mod.shellWord(ctx, p.dest) })),
        .only_file => |p| {
            const suffix = try cmd_mod.shellQuote(ctx, p.suffix);
            const what = try ctx.print("{s} \"{s}\"", .{ suffix, p.dir });
            try lines.appendSlice(a, &.{
                "sindri_only=",
                try ctx.print("for sindri_f in \"{s}\"/*{s}; do", .{ p.dir, suffix }),
                "  [ -f \"$sindri_f\" ] || continue",
                try ctx.print("  [ -z \"$sindri_only\" ] || {{ printf 'more than one %s file in %s\\n' {s} >&2; exit 1; }}", .{what}),
                "  sindri_only=\"$sindri_f\"",
                "done",
                try ctx.print("[ -n \"$sindri_only\" ] || {{ printf 'no %s file in %s\\n' {s} >&2; exit 1; }}", .{what}),
                try ctx.print("cp \"$sindri_only\" {s}", .{try cmd_mod.shellWord(ctx, p.dest)}),
            });
        },
        .copy_to_workspace => |paths| if (place == .workspace) for (paths) |path| {
            const q = try cmd_mod.shellQuote(ctx, path);
            try lines.appendSlice(a, &.{
                try ctx.print("mkdir -p \"$(dirname {s})\"", .{q}),
                try ctx.print("rm -f {s}", .{q}),
                try ctx.print("cp \"$SINDRI_OUTPUTS\"/{s} {s}", .{ q, q }),
            });
        },
        .stop_unless_args => if (place == .workspace) try lines.append(a, "[ \"$#\" -gt 0 ] || exit 0"),
        .script => |p| {
            for (p.vars) |v| try lines.append(a, try ctx.print("{s}={s}", .{ v.name, try cmd_mod.shellWord(ctx, v.value) }));
            try lines.appendSlice(a, p.lines);
        },
    }
}

fn appendStepArgs(ctx: *Context, s: Step, out: *std.ArrayList(Arg)) Error!void {
    const a = ctx.arena;
    switch (s) {
        .run, .run_to_stderr => |c| try out.appendSlice(a, c.argsOf()),
        .run_each => |p| {
            try out.appendSlice(a, p.cmd.argsOf());
            try out.appendSlice(a, p.items);
        },
        .run_to => |p| {
            try out.appendSlice(a, p.cmd.argsOf());
            try out.append(a, p.dest);
        },
        .untar => |p| try out.append(a, p.archive),
        .tar => |p| try out.append(a, p.archive),
        .mkdir_parent => |path| try out.append(a, path),
        .copy => |p| try out.appendSlice(a, &.{ p.src, p.dest }),
        .only_file => |p| try out.append(a, p.dest),
        .script => |p| for (p.vars) |v| try out.append(a, v.value),
        else => {},
    }
}

fn scratchDir(ctx: *Context, v: []const u8) Error![]const u8 {
    const fixed = [_]struct { []const u8, []const u8 }{
        .{ "HOME", ".sindri-home" },
        .{ "CARGO_HOME", ".sindri-cargo-home" },
        .{ "CARGO_TARGET_DIR", ".sindri-cargo-target" },
        .{ "ZIG_GLOBAL_CACHE_DIR", ".sindri-zig-cache" },
    };
    for (fixed) |f| if (std.mem.eql(u8, f[0], v)) return f[1];
    const lower = try std.ascii.allocLowerString(ctx.arena, v);
    std.mem.replaceScalar(u8, lower, '_', '-');
    return ctx.print(".sindri-{s}", .{lower});
}

fn compression(archive: Arg) []const u8 {
    const name = switch (archive) {
        .in, .out, .lit => |p| p,
        else => "",
    };
    const endsWith = std.mem.endsWith;
    if (endsWith(u8, name, ".tar.xz") or endsWith(u8, name, ".txz")) return "J";
    if (endsWith(u8, name, ".tar.gz") or endsWith(u8, name, ".tgz")) return "z";
    return "";
}

const testing = @import("testing.zig");

fn expectArgv(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqualDeep(expected, actual);
}

fn expectScript(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(@as(usize, 4), actual.len);
    try std.testing.expectEqualStrings("/bin/sh", actual[0]);
    try std.testing.expectEqualStrings("-c", actual[1]);
    try std.testing.expectEqualStrings("--", actual[3]);
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(std.testing.allocator);
    for (expected, 0..) |line, i| {
        if (i > 0) try joined.append(std.testing.allocator, '\n');
        try joined.appendSlice(std.testing.allocator, line);
    }
    try std.testing.expectEqualStrings(joined.items, actual[2]);
}

fn zig(ctx: *Context) !Cmd {
    return (try Cmd.init("zig").arg(ctx, "build")).inDir("apps/sindri");
}

test "a single plain run step needs no shell" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const bun = try Cmd.init("bun").arg(ctx, "test");
    try expectArgv(&.{ "bun", "test", "./scripts" }, try render(ctx, &.{.{ .run = try (try bun.input(ctx, "./scripts")).rest(ctx) }}, .sandbox));
    try expectArgv(&.{ "bun", "test" }, try render(ctx, &.{.{ .run = try bun.rest(ctx) }}, .workspace));
}

test "a shell script execs its last run step" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const compile = try (try (try Cmd.init("bun").arg(ctx, "build")).input(ctx, "src/main.ts")).args(ctx, &.{ Arg.optEqOf("--outfile", .{ .out = "dist/my app" }), .{ .lit = "--define=X='$y'" } });
    try expectScript(&.{
        "set -eu",
        "mkdir -p \"$(dirname 'dist/my app')\"",
        "exec 'bun' 'build' 'src/main.ts' '--outfile=dist/my app' '--define=X='\\''$y'\\'''",
    }, try render(ctx, &.{ .{ .mkdir_parent = .{ .out = "dist/my app" } }, .{ .run = compile } }, .sandbox));
    const bun = try Cmd.init("bun").arg(ctx, "test");
    try expectScript(&.{ "set -eu", "cd 'pkg' && exec 'bun' 'test'" }, try render(ctx, &.{.{ .run = bun.inDir("pkg") }}, .sandbox));
    try expectScript(&.{ "set -eu", "cd \"$SINDRI_WORKSPACE_ROOT\"", "exec 'bun' 'test' 'a'" }, try render(ctx, &.{.{ .run = try bun.input(ctx, "a") }}, .workspace));
}

test "stop_unless_args only stops in the workspace" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const replay = [_]Step{ .stop_unless_args, .{ .run = try (try (try zig(ctx)).arg(ctx, "test")).rest(ctx) } };
    try expectScript(&.{ "set -eu", "cd 'apps/sindri' && exec 'zig' 'build' 'test' \"$@\"" }, try render(ctx, &replay, .sandbox));
    try expectScript(&.{ "set -eu", "cd \"$SINDRI_WORKSPACE_ROOT\"", "[ \"$#\" -gt 0 ] || exit 0", "cd 'apps/sindri' && exec 'zig' 'build' 'test' \"$@\"" }, try render(ctx, &replay, .workspace));
}

test "a list stops without arguments only when it stops before any other step" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const run = Step{ .run = try (try zig(ctx)).rest(ctx) };
    try std.testing.expect(stopsWithoutArgs(&.{ .stop_unless_args, run }));
    try std.testing.expect(!stopsWithoutArgs(&.{ .{ .copy_to_workspace = &.{"dist/app"} }, .stop_unless_args, run }));
    try std.testing.expect(!stopsWithoutArgs(&.{run}));
    try std.testing.expect(!stopsWithoutArgs(&.{}));
}

test "scratch, untar, runs and tar render in order" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const z = try zig(ctx);
    const build = try z.args(ctx, &.{ .{ .lit = "test" }, Arg.optEqOf("-Dwasmtime-prefix", .{ .toolchain = "wasmtime" }), Arg.optEqOf("-Drust-ffi", .{ .in = "dist/libffi.a" }) });
    const list = [_]Step{
        .{ .scratch = &.{ "HOME", "ZIG_GLOBAL_CACHE_DIR" } },
        .{ .untar = .{ .archive = .{ .in = "libs/zig/curl/zig-cache.tar.xz" }, .dir = "$ZIG_GLOBAL_CACHE_DIR" } },
        .{ .run = try z.flag(ctx, "--fetch") },
        .{ .run = build },
        .{ .tar = .{ .dir = "$ZIG_GLOBAL_CACHE_DIR", .archive = .{ .out = "apps/sindri/cache.tar.xz" } } },
    };
    try expectScript(&.{
        "set -eu",
        "export TMPDIR=/tmp HOME=\"$PWD/.sindri-home\" ZIG_GLOBAL_CACHE_DIR=\"$PWD/.sindri-zig-cache\"",
        "mkdir -p \"$HOME\" \"$ZIG_GLOBAL_CACHE_DIR\"",
        "mkdir -p \"$ZIG_GLOBAL_CACHE_DIR\"",
        "tar -xf 'libs/zig/curl/zig-cache.tar.xz' -C \"$ZIG_GLOBAL_CACHE_DIR\"",
        "(cd 'apps/sindri' && 'zig' 'build' '--fetch')",
        "(cd 'apps/sindri' && 'zig' 'build' 'test' '-Dwasmtime-prefix='\"$SINDRI_TOOLCHAIN_WASMTIME\" '-Drust-ffi=../../dist/libffi.a')",
        "mkdir -p \"$(dirname 'apps/sindri/cache.tar.xz')\"",
        "tar -cJf 'apps/sindri/cache.tar.xz' -C \"$ZIG_GLOBAL_CACHE_DIR\" .",
    }, try render(ctx, &list, .sandbox));
}

test "build collects outputs, env, toolchains and the argv" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = "dist/app";
    var a = try Action.init(2).steps(ctx, &.{
        .{ .mkdir_parent = .{ .out = out } },
        .{ .run_to = .{ .cmd = try Cmd.init("cat").input(ctx, "a"), .dest = .{ .out = "dist/cat.txt" } } },
        .{ .copy = .{ .src = .{ .in = "a" }, .dest = .{ .out = "dist/copy" } } },
    });
    a = try a.run(ctx, try (try Cmd.init("bun").arg(ctx, "build")).args(ctx, &.{Arg.optEqOf("--outfile", .{ .out = out })}));
    a = try a.toolchains(ctx, &.{"bun"});
    a = try a.stores(ctx, &.{.{ .role = "bun_packages", .label = "//:bun-store" }});
    a = try a.stores(ctx, &.{.{ .role = "extra", .label = "//x:extra" }});
    a = try a.env(ctx, "PATH", "/opt/bin");
    a = try a.env(ctx, "CI", "1");
    a = try a.extraOutputs(ctx, &.{"dist/app.map"});
    const built = try a.build(ctx);
    try expectArgv(&.{ "dist/app", "dist/cat.txt", "dist/copy", "dist/app.map" }, built.outputs);
    try std.testing.expectEqual(@as(u64, 2), built.input_depset);
    try expectArgv(&.{"bun"}, built.toolchains);
    try std.testing.expectEqualDeep(@as([]const root.StoreRequest, &.{ .{ .role = "bun_packages", .label = "//:bun-store" }, .{ .role = "extra", .label = "//x:extra" } }), built.stores);
    try std.testing.expectEqualDeep(@as([]const EnvVar, &.{ .{ .key = "PATH", .value = "/opt/bin" }, .{ .key = "CI", .value = "1" } }), built.env);
    try std.testing.expectEqual(@as(usize, 0), built.platform_properties.len);
    try std.testing.expectEqual(root.Exec.any, built.exec);
    try std.testing.expectEqualStrings("/bin/sh", built.argv[0]);
    const simple = try (try Action.init(0).run(ctx, try (try Cmd.init("bun").arg(ctx, "x")).output(ctx, "dist/y"))).build(ctx);
    try expectArgv(&.{ "bun", "x", "dist/y" }, simple.argv);
    try expectArgv(&.{"dist/y"}, simple.outputs);
    try std.testing.expectEqualDeep(@as([]const EnvVar, &default_env), simple.env);
    try std.testing.expectEqual(@as(usize, 0), simple.stores.len);
}

test "env replaces a key by moving it to the end, outputs keep the first of duplicates" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    var a = try Action.init(0).env(ctx, "A", "1");
    a = try a.env(ctx, "PATH", "/x");
    a = try a.env(ctx, "A", "2");
    a = try a.step(ctx, .{ .copy = .{ .src = .{ .in = "a" }, .dest = .{ .out = "dist/b" } } });
    a = try a.extraOutputs(ctx, &.{ "dist/c", "dist/b", "dist/c" });
    const built = try a.onTarget().build(ctx);
    try std.testing.expectEqualDeep(@as([]const EnvVar, &.{ .{ .key = "PATH", .value = "/x" }, .{ .key = "A", .value = "2" } }), built.env);
    try expectArgv(&.{ "dist/b", "dist/c" }, built.outputs);
    try std.testing.expectEqual(root.Exec.target, built.exec);
}

test "steps copies the lists it is given" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    var files = [_][]const u8{"a"};
    const a = try Action.init(0).step(ctx, .{ .require_files = .{ .files = &files, .hint = "h" } });
    files[0] = "b";
    try expectArgv(&.{"a"}, a.step_list[0].require_files.files);
}

test "copy_to_workspace copies outputs back only in the workspace" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const list = [_]Step{ .{ .copy_to_workspace = &.{"dist/my app"} }, .stop_unless_args };
    try expectScript(&.{
        "set -eu",
        "SINDRI_OUTPUTS=\"$PWD\"",
        "cd \"$SINDRI_WORKSPACE_ROOT\"",
        "mkdir -p \"$(dirname 'dist/my app')\"",
        "rm -f 'dist/my app'",
        "cp \"$SINDRI_OUTPUTS\"/'dist/my app' 'dist/my app'",
        "[ \"$#\" -gt 0 ] || exit 0",
    }, try render(ctx, &list, .workspace));
    try expectScript(&.{"set -eu"}, try render(ctx, &list, .sandbox));
}

test "run_to_stderr redirects to stderr" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const install = try (try Cmd.init("bun").arg(ctx, "install")).flag(ctx, "--frozen-lockfile");
    const x = (try Cmd.init("bun").arg(ctx, "x")).inDir("pkg");
    try expectScript(&.{
        "set -eu",
        "cd \"$SINDRI_WORKSPACE_ROOT\"",
        "'bun' 'install' '--frozen-lockfile' >&2",
        "(cd 'pkg' && 'bun' 'x') >&2",
        "exec 'bun' \"$@\"",
    }, try render(ctx, &.{ .{ .run_to_stderr = install }, .{ .run_to_stderr = x }, .{ .run = try Cmd.init("bun").rest(ctx) } }, .workspace));
}

test "temp_dir and script keep the shell, and traps accumulate" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try expectScript(&.{
        "set -eu",
        "A=\"$(mktemp -d \"${TMPDIR:-/tmp}/sindri.XXXXXX\")\"",
        "trap 'rm -rf \"$A\"' EXIT",
        "'ls'",
    }, try render(ctx, &.{ .{ .temp_dir = "A" }, .{ .run = Cmd.init("ls") } }, .sandbox));
    try expectScript(&.{ "set -eu", "f() { echo ok; }", "'f'" }, try render(ctx, &.{ .{ .script = .{ .lines = &.{"f() { echo ok; }"} } }, .{ .run = Cmd.init("f") } }, .sandbox));
    try expectScript(&.{
        "set -eu",
        "A=\"$(mktemp -d \"${TMPDIR:-/tmp}/sindri.XXXXXX\")\"",
        "trap 'rm -rf \"$A\"' EXIT",
        "B=\"$(mktemp -d \"${TMPDIR:-/tmp}/sindri.XXXXXX\")\"",
        "trap 'rm -rf \"$A\" \"$B\"' EXIT",
    }, try render(ctx, &.{ .{ .temp_dir = "A" }, .{ .temp_dir = "B" } }, .sandbox));
}

test "run_each runs the command for every item and fails at the end" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const roc = (try Cmd.init("roc").arg(ctx, "check")).inDir("libs/roc");
    try expectScript(&.{
        "set -eu",
        "cd \"$SINDRI_WORKSPACE_ROOT\"",
        "sindri_status=0",
        "for sindri_each in 'a.roc' \"$@\"; do",
        "  (cd 'libs/roc' && 'roc' 'check' \"$sindri_each\") || { printf '%s failed for %s\\n' 'roc check' \"$sindri_each\" >&2; sindri_status=1; }",
        "done",
        "[ \"$sindri_status\" -eq 0 ] || exit \"$sindri_status\"",
    }, try render(ctx, &.{.{ .run_each = .{ .cmd = roc, .items = &.{ .{ .in = "libs/roc/a.roc" }, .rest } } }}, .workspace));
}

test "require_files, only_file, script variables and the bun offline install" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const list = [_]Step{
        .{ .require_files = .{ .files = &.{ "package.json", "bun.lock" }, .hint = "add //:bun-workspace to this target's deps" } },
        .{ .only_file = .{ .dir = "$CARGO_TARGET_DIR/release", .suffix = ".a", .dest = .{ .out = "dist/lib.a" } } },
        .{ .script = .{ .lines = &.{"echo \"$NAME\" \"$OUT\""}, .vars = &.{ .{ .name = "NAME", .value = .{ .lit = "it's" } }, .{ .name = "OUT", .value = .{ .out = "dist/x" } } } } },
        .bun_offline_install,
    };
    try expectScript(&.{
        "set -eu",
        "for sindri_f in 'package.json' 'bun.lock'; do",
        "  [ -f \"$sindri_f\" ] || { printf 'missing input %s: %s\\n' \"$sindri_f\" 'add //:bun-workspace to this target'\\''s deps' >&2; exit 1; }",
        "done",
        "sindri_only=",
        "for sindri_f in \"$CARGO_TARGET_DIR/release\"/*'.a'; do",
        "  [ -f \"$sindri_f\" ] || continue",
        "  [ -z \"$sindri_only\" ] || { printf 'more than one %s file in %s\\n' '.a' \"$CARGO_TARGET_DIR/release\" >&2; exit 1; }",
        "  sindri_only=\"$sindri_f\"",
        "done",
        "[ -n \"$sindri_only\" ] || { printf 'no %s file in %s\\n' '.a' \"$CARGO_TARGET_DIR/release\" >&2; exit 1; }",
        "cp \"$sindri_only\" 'dist/lib.a'",
        "NAME='it'\\''s'",
        "OUT='dist/x'",
        "echo \"$NAME\" \"$OUT\"",
        "BUN_CACHE=\"$PWD/.sindri-bun-cache\"",
        "mkdir -p \"$BUN_CACHE\"",
        "link_packages() { [ -e \"$1\" ] || return 0; ln -s \"$@\" \"$BUN_CACHE/\"; }",
        "link_packages \"$(cd \"$SINDRI_TOOLCHAIN_BUN_PACKAGES\" && pwd)\"/*",
        "bun install --frozen-lockfile --offline --cache-dir \"$BUN_CACHE\"",
    }, try render(ctx, &list, .sandbox));
    try expectArgv(&.{ "dist/lib.a", "dist/x" }, try outputs(ctx, &list));
}

test "scratch directories, compression and the workspace root" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try expectScript(&.{
        "set -eu",
        "cd \"$SINDRI_WORKSPACE_ROOT\"",
        "export TMPDIR=/tmp CARGO_HOME=\"$SINDRI_WORKSPACE_ROOT/.sindri-cargo-home\" CARGO_TARGET_DIR=\"$SINDRI_WORKSPACE_ROOT/.sindri-cargo-target\" BUN_INSTALL_CACHE=\"$SINDRI_WORKSPACE_ROOT/.sindri-bun-install-cache\"",
        "mkdir -p \"$CARGO_HOME\" \"$CARGO_TARGET_DIR\" \"$BUN_INSTALL_CACHE\"",
        "mkdir -p \"$(dirname 'a.tgz')\"",
        "tar -czf 'a.tgz' -C \"d\" .",
        "mkdir -p \"$(dirname 'b.tar')\"",
        "tar -cf 'b.tar' -C \"d\" .",
        "mkdir -p \"$(dirname \"$OUT\")\"",
        "tar -cf \"$OUT\" -C \"d\" .",
    }, try render(ctx, &.{
        .{ .scratch = &.{ "CARGO_HOME", "CARGO_TARGET_DIR", "BUN_INSTALL_CACHE" } },
        .{ .tar = .{ .dir = "d", .archive = .{ .out = "a.tgz" } } },
        .{ .tar = .{ .dir = "d", .archive = .{ .lit = "b.tar" } } },
        .{ .tar = .{ .dir = "d", .archive = .{ .env = "OUT" } } },
    }, .workspace));
    try expectScript(&.{"set -eu"}, try render(ctx, &.{}, .sandbox));
}

test "scriptLines splits a multiline literal into the script lines a Script step takes" {
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "a() { echo '\\n'; }", "", "b" }), scriptLines(
        \\a() { echo '\n'; }
        \\
        \\b
    ));
}
