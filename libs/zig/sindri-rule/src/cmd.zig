const std = @import("std");
const root = @import("root.zig");
const Context = root.Context;
const Error = root.Error;

pub const Place = enum { sandbox, workspace };

pub const ToolchainPath = struct { name: []const u8, path: []const u8 };

pub const Value = union(enum) {
    lit: []const u8,
    in: []const u8,
    out: []const u8,
    env: []const u8,
    toolchain: []const u8,
    toolchain_path: ToolchainPath,
    rest,
};

pub const Option = struct { name: []const u8, value: Value };

pub const Arg = union(enum) {
    lit: []const u8,
    in: []const u8,
    out: []const u8,
    env: []const u8,
    toolchain: []const u8,
    toolchain_path: ToolchainPath,
    rest,
    opt: Option,
    opt_eq: Option,

    pub fn of(v: Value) Arg {
        return switch (v) {
            inline else => |payload, tag| @unionInit(Arg, @tagName(tag), payload),
        };
    }

    pub fn optOf(name: []const u8, value: Value) Arg {
        return .{ .opt = .{ .name = name, .value = value } };
    }

    pub fn optEqOf(name: []const u8, value: Value) Arg {
        return .{ .opt_eq = .{ .name = name, .value = value } };
    }
};

pub const Cmd = struct {
    program: []const u8,
    arguments: []const Arg = &.{},
    dir: []const u8 = "",

    pub fn init(program: []const u8) Cmd {
        return .{ .program = program };
    }

    pub fn args(self: Cmd, ctx: *Context, list: []const Arg) Error!Cmd {
        var out = self;
        out.arguments = try ctx.concat(Arg, &.{ self.arguments, list });
        return out;
    }

    pub fn arg(self: Cmd, ctx: *Context, s: []const u8) Error!Cmd {
        return self.args(ctx, &.{.{ .lit = s }});
    }

    pub fn flag(self: Cmd, ctx: *Context, f: []const u8) Error!Cmd {
        return self.args(ctx, &.{.{ .lit = f }});
    }

    pub fn opt(self: Cmd, ctx: *Context, name: []const u8, s: []const u8) Error!Cmd {
        return self.args(ctx, &.{Arg.optOf(name, .{ .lit = s })});
    }

    pub fn optEq(self: Cmd, ctx: *Context, name: []const u8, s: []const u8) Error!Cmd {
        return self.args(ctx, &.{Arg.optEqOf(name, .{ .lit = s })});
    }

    pub fn input(self: Cmd, ctx: *Context, path: []const u8) Error!Cmd {
        return self.args(ctx, &.{.{ .in = path }});
    }

    pub fn output(self: Cmd, ctx: *Context, path: []const u8) Error!Cmd {
        return self.args(ctx, &.{.{ .out = path }});
    }

    pub fn rest(self: Cmd, ctx: *Context) Error!Cmd {
        return self.args(ctx, &.{.rest});
    }

    pub fn inDir(self: Cmd, dir: []const u8) Cmd {
        var out = self;
        out.dir = dir;
        return out;
    }

    pub fn render(self: Cmd, ctx: *Context) Error![]const []const u8 {
        const ws = try words(ctx, self);
        const out = try ctx.arena.alloc([]const u8, ws.len + 1);
        out[0] = self.program;
        for (ws, out[1..]) |w, *o| o.* = try plainWord(ctx, w);
        return out;
    }

    pub fn argsOf(self: Cmd) []const Arg {
        return self.arguments;
    }

    pub fn outputs(self: Cmd, ctx: *Context) Error![]const []const u8 {
        return outputsOf(ctx, self.arguments);
    }

    pub fn shellWords(self: Cmd, ctx: *Context, list: []const Arg) Error![]const u8 {
        const dir = try pathComponents(ctx, self.dir);
        var ws: std.ArrayList(Word) = .empty;
        for (list) |a| try argWords(ctx, a, dir, &ws);
        return joinQuoted(ctx, &.{}, ws.items);
    }

    pub fn shellLine(self: Cmd, ctx: *Context) Error![]const u8 {
        const line = try commandText(ctx, self);
        if (self.dir.len == 0) return line;
        return ctx.print("(cd {s} && {s})", .{ try shellQuote(ctx, self.dir), line });
    }

    pub fn execLine(self: Cmd, ctx: *Context) Error![]const u8 {
        const line = try ctx.print("exec {s}", .{try commandText(ctx, self)});
        if (self.dir.len == 0) return line;
        return ctx.print("cd {s} && {s}", .{ try shellQuote(ctx, self.dir), line });
    }

    pub fn direct(self: Cmd, ctx: *Context, place: Place) Error!?[]const []const u8 {
        if (self.dir.len != 0) return null;
        switch (place) {
            .sandbox => {
                var kept: std.ArrayList(Arg) = .empty;
                for (self.arguments) |a| if (a != .rest) try kept.append(ctx.arena, a);
                if (!plain(kept.items, place)) return null;
                var c = self;
                c.arguments = kept.items;
                return try c.render(ctx);
            },
            .workspace => {
                const n = self.arguments.len;
                if (n == 0 or self.arguments[n - 1] != .rest) return null;
                const head = self.arguments[0 .. n - 1];
                if (!plain(head, place)) return null;
                var c = self;
                c.arguments = head;
                return try c.render(ctx);
            },
        }
    }
};

pub fn outputsOf(ctx: *Context, arguments: []const Arg) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (arguments) |a| if (argOutput(a)) |p| try out.append(ctx.arena, p);
    return out.items;
}

pub fn toolchainsOf(ctx: *Context, arguments: []const Arg) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (arguments) |a| if (argToolchain(a)) |name| try out.append(ctx.arena, name);
    return out.items;
}

pub fn shellWord(ctx: *Context, a: Arg) Error![]const u8 {
    var ws: std.ArrayList(Word) = .empty;
    try argWords(ctx, a, &.{}, &ws);
    return joinQuoted(ctx, &.{}, ws.items);
}

pub fn shellQuote(ctx: *Context, s: []const u8) Error![]const u8 {
    const escaped = try std.mem.replaceOwned(u8, ctx.arena, s, "'", "'\\''");
    return ctx.print("'{s}'", .{escaped});
}

const Part = union(enum) { text: []const u8, variable: []const u8 };

const Word = []const Part;

fn commandText(ctx: *Context, cmd: Cmd) Error![]const u8 {
    return joinQuoted(ctx, &.{try shellQuote(ctx, cmd.program)}, try words(ctx, cmd));
}

fn joinQuoted(ctx: *Context, prefix: []const []const u8, ws: []const Word) Error![]const u8 {
    const all = try ctx.arena.alloc([]const u8, prefix.len + ws.len);
    @memcpy(all[0..prefix.len], prefix);
    for (ws, all[prefix.len..]) |w, *o| o.* = try quotedWord(ctx, w);
    return std.mem.join(ctx.arena, " ", all);
}

fn words(ctx: *Context, cmd: Cmd) Error![]const Word {
    const dir = try pathComponents(ctx, cmd.dir);
    var ws: std.ArrayList(Word) = .empty;
    for (cmd.arguments) |a| try argWords(ctx, a, dir, &ws);
    return ws.items;
}

fn argWords(ctx: *Context, a: Arg, dir: []const []const u8, out: *std.ArrayList(Word)) Error!void {
    const word: Word = switch (a) {
        .lit => |s| try ctx.list(Part, &.{.{ .text = s }}),
        .in, .out => |path| try ctx.list(Part, &.{.{ .text = try relative(ctx, dir, path) }}),
        .env => |name| try ctx.list(Part, &.{.{ .variable = name }}),
        .toolchain => |name| try ctx.list(Part, &.{.{ .variable = try toolchainVar(ctx, name) }}),
        .toolchain_path => |tp| try ctx.list(Part, &.{
            .{ .variable = try toolchainVar(ctx, tp.name) },
            .{ .text = try ctx.print("/{s}", .{tp.path}) },
        }),
        .rest => try ctx.list(Part, &.{.{ .variable = "@" }}),
        .opt => |o| {
            try out.append(ctx.arena, try ctx.list(Part, &.{.{ .text = o.name }}));
            return argWords(ctx, Arg.of(o.value), dir, out);
        },
        .opt_eq => |o| {
            var value: std.ArrayList(Word) = .empty;
            try argWords(ctx, Arg.of(o.value), dir, &value);
            const name: Part = .{ .text = try ctx.print("{s}=", .{o.name}) };
            if (value.items.len == 0) return out.append(ctx.arena, try ctx.list(Part, &.{name}));
            try out.append(ctx.arena, try ctx.concat(Part, &.{ &.{name}, value.items[0] }));
            return out.appendSlice(ctx.arena, value.items[1..]);
        },
    };
    try out.append(ctx.arena, word);
}

fn argOutput(a: Arg) ?[]const u8 {
    return switch (a) {
        .out => |path| path,
        .opt, .opt_eq => |o| argOutput(Arg.of(o.value)),
        else => null,
    };
}

fn argToolchain(a: Arg) ?[]const u8 {
    return switch (a) {
        .toolchain => |name| name,
        .toolchain_path => |tp| tp.name,
        .opt, .opt_eq => |o| argToolchain(Arg.of(o.value)),
        else => null,
    };
}

fn usesVar(a: Arg) bool {
    return switch (a) {
        .env, .toolchain, .toolchain_path, .rest => true,
        .opt, .opt_eq => |o| usesVar(Arg.of(o.value)),
        else => false,
    };
}

fn usesPath(a: Arg) bool {
    return switch (a) {
        .in, .out => true,
        .opt, .opt_eq => |o| usesPath(Arg.of(o.value)),
        else => false,
    };
}

fn plain(list: []const Arg, place: Place) bool {
    for (list) |a| if (usesVar(a) or (place == .workspace and usesPath(a))) return false;
    return true;
}

fn toolchainVar(ctx: *Context, name: []const u8) Error![]const u8 {
    return ctx.print("SINDRI_TOOLCHAIN_{s}", .{try std.ascii.allocUpperString(ctx.arena, name)});
}

fn plainWord(ctx: *Context, parts: Word) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (parts) |p| switch (p) {
        .text => |s| try out.appendSlice(ctx.arena, s),
        .variable => |v| {
            try out.append(ctx.arena, '$');
            try out.appendSlice(ctx.arena, v);
        },
    };
    return out.items;
}

fn quotedWord(ctx: *Context, parts: Word) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pending: std.ArrayList([]const u8) = .empty;
    for (parts) |p| switch (p) {
        .text => |s| try pending.append(ctx.arena, s),
        .variable => |v| {
            try out.appendSlice(ctx.arena, try flush(ctx, pending.items));
            pending = .empty;
            try out.appendSlice(ctx.arena, try ctx.print("\"${s}\"", .{v}));
        },
    };
    try out.appendSlice(ctx.arena, try flush(ctx, pending.items));
    if (out.items.len == 0) return shellQuote(ctx, "");
    return out.items;
}

fn flush(ctx: *Context, texts: []const []const u8) Error![]const u8 {
    if (texts.len == 0) return "";
    return shellQuote(ctx, try std.mem.concat(ctx.arena, u8, texts));
}

fn pathComponents(ctx: *Context, path: []const u8) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |c| {
        if (c.len == 0 or std.mem.eql(u8, c, ".")) continue;
        try out.append(ctx.arena, c);
    }
    return out.items;
}

fn relative(ctx: *Context, dir: []const []const u8, path: []const u8) Error![]const u8 {
    if (dir.len == 0 or std.mem.startsWith(u8, path, "/")) return path;
    const target = try pathComponents(ctx, path);
    var common: usize = 0;
    while (common < dir.len and common < target.len and std.mem.eql(u8, dir[common], target[common])) common += 1;
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.appendNTimes(ctx.arena, "..", dir.len - common);
    try parts.appendSlice(ctx.arena, target[common..]);
    if (parts.items.len == 0) return ".";
    return std.mem.join(ctx.arena, "/", parts.items);
}

const testing = @import("testing.zig");
const expectStrings = std.testing.expectEqualStrings;

fn expectList(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqualDeep(expected, actual);
}

test "shellLine quotes every word, escaping single quotes" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const cmd = try Cmd.init("echo").args(ctx, &.{ .{ .lit = "a b" }, .{ .lit = "it's" }, .{ .lit = "$HOME" }, .{ .lit = "" }, .{ .lit = "x\ny" } });
    try expectStrings("'echo' 'a b' 'it'\\''s' '$HOME' '' 'x\ny'", try cmd.shellLine(ctx));
}

test "every argument kind renders plainly and quoted, and toolchains are collected" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    var cmd = try Cmd.init("tool").flag(ctx, "--check");
    cmd = try cmd.opt(ctx, "--filter", "pkg...");
    cmd = try cmd.optEq(ctx, "--outfile", "a b");
    cmd = try cmd.input(ctx, "src/main.ts");
    cmd = try cmd.output(ctx, "dist/app");
    cmd = try cmd.args(ctx, &.{
        .{ .env = "TARGET" },
        .{ .toolchain = "wasmtime" },
        Arg.optOf("--target", .{ .env = "TARGET" }),
        Arg.optEqOf("-Dprefix", .{ .toolchain = "zig_cc" }),
        .{ .toolchain_path = .{ .name = "rule_scripts", .path = "a b.ts" } },
        .rest,
    });
    try expectList(&.{ "tool", "--check", "--filter", "pkg...", "--outfile=a b", "src/main.ts", "dist/app", "$TARGET", "$SINDRI_TOOLCHAIN_WASMTIME", "--target", "$TARGET", "-Dprefix=$SINDRI_TOOLCHAIN_ZIG_CC", "$SINDRI_TOOLCHAIN_RULE_SCRIPTS/a b.ts", "$@" }, try cmd.render(ctx));
    try expectStrings("'tool' '--check' '--filter' 'pkg...' '--outfile=a b' 'src/main.ts' 'dist/app' \"$TARGET\" \"$SINDRI_TOOLCHAIN_WASMTIME\" '--target' \"$TARGET\" '-Dprefix='\"$SINDRI_TOOLCHAIN_ZIG_CC\" \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/a b.ts' \"$@\"", try cmd.shellLine(ctx));
    try expectList(&.{ "wasmtime", "zig_cc", "rule_scripts" }, try toolchainsOf(ctx, cmd.argsOf()));
}

test "paths are relative to the command's directory" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const cmd = try (try Cmd.init("zig").arg(ctx, "build")).inDir("apps/sindri").args(ctx, &.{
        Arg.optEqOf("-Drust-ffi", .{ .in = "dist/libffi.a" }),
        .{ .in = "apps/sindri/build.zig" },
        .{ .in = "apps/sindri" },
        .{ .out = "apps/other/x" },
        .{ .in = "./scripts" },
    });
    try expectList(&.{ "zig", "build", "-Drust-ffi=../../dist/libffi.a", "build.zig", ".", "../other/x", "../../scripts" }, try cmd.render(ctx));
    try expectStrings("(cd 'apps/sindri' && 'zig' 'build' '-Drust-ffi=../../dist/libffi.a' 'build.zig' '.' '../other/x' '../../scripts')", try cmd.shellLine(ctx));
    try expectStrings("cd 'apps/sindri' && exec 'zig' 'build' '-Drust-ffi=../../dist/libffi.a' 'build.zig' '.' '../other/x' '../../scripts'", try cmd.execLine(ctx));
    try expectList(&.{ "bun", "test", "./scripts" }, try (try (try Cmd.init("bun").arg(ctx, "test")).input(ctx, "./scripts")).render(ctx));
}

test "relative keeps absolute paths and handles dot and trailing-slash directories" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const cmd = Cmd.init("x").inDir("./a/b/");
    try expectList(&.{ "x", "/abs/p", "..", "../c", "../../d/e", "." }, try (try cmd.args(ctx, &.{ .{ .in = "/abs/p" }, .{ .in = "a" }, .{ .in = "a/c" }, .{ .out = "d//e" }, .{ .in = "a/b/." } })).render(ctx));
    try expectList(&.{ "x", "a" }, try (try Cmd.init("x").inDir("./").input(ctx, "a")).render(ctx));
}

test "args built from lists append in order" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const Dep = struct { []const u8, []const u8 };
    const build = struct {
        fn f(c: *Context, aot: bool, flags: []const []const u8, deps: []const Dep) ![]const []const u8 {
            var cmd = try Cmd.init("bun").arg(c, "build");
            if (aot) cmd = try cmd.args(c, &.{.{ .lit = "--aot" }});
            for (flags) |fl| cmd = try cmd.args(c, &.{.{ .lit = fl }});
            for (deps) |d| cmd = try cmd.args(c, &.{Arg.optEqOf(try c.print("-D{s}", .{d[0]}), .{ .in = d[1] })});
            return cmd.render(c);
        }
    }.f;
    try expectList(&.{ "bun", "build", "--aot", "--minify", "-Dffi=dist/a.a", "-Dz=dist/z.a" }, try build(ctx, true, &.{"--minify"}, &.{ .{ "ffi", "dist/a.a" }, .{ "z", "dist/z.a" } }));
    try expectList(&.{ "bun", "build" }, try build(ctx, false, &.{}, &.{}));
}

test "outputs are the Out paths, also inside options" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const cmd = try (try Cmd.init("bun").input(ctx, "a.ts")).args(ctx, &.{ Arg.optEqOf("--outfile", .{ .out = "dist/app" }), Arg.optOf("--map", .{ .out = "dist/app.map" }), .{ .lit = "dist/not-out" } });
    try expectList(&.{ "dist/app", "dist/app.map" }, try cmd.outputs(ctx));
}

test "direct runs without a shell only when nothing needs one" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const bun = try Cmd.init("bun").arg(ctx, "test");
    try expectList(&.{ "bun", "test", "a" }, (try (try (try bun.input(ctx, "a")).rest(ctx)).direct(ctx, .sandbox)).?);
    try expectList(&.{ "bun", "test" }, (try (try bun.rest(ctx)).direct(ctx, .workspace)).?);
    try std.testing.expectEqual(null, try bun.direct(ctx, .workspace));
    try std.testing.expectEqual(null, try (try (try bun.input(ctx, "a")).rest(ctx)).direct(ctx, .workspace));
    try std.testing.expectEqual(null, try (try (try bun.rest(ctx)).arg(ctx, "x")).direct(ctx, .workspace));
    try std.testing.expectEqual(null, try (try bun.args(ctx, &.{.{ .env = "X" }})).direct(ctx, .sandbox));
    try std.testing.expectEqual(null, try bun.inDir("pkg").direct(ctx, .sandbox));
    try expectList(&.{"bun"}, (try Cmd.init("bun").direct(ctx, .sandbox)).?);
    try std.testing.expectEqual(null, try Cmd.init("bun").direct(ctx, .workspace));
}

test "shellWord and shellWords quote single arguments, relative to the command's directory" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try expectStrings("'--map' 'dist/a b'", try shellWord(ctx, Arg.optOf("--map", .{ .out = "dist/a b" })));
    try expectStrings("''", try shellWord(ctx, .{ .lit = "" }));
    try expectStrings("'a.roc' \"$@\"", try Cmd.init("roc").inDir("libs/roc").shellWords(ctx, &.{ .{ .in = "libs/roc/a.roc" }, .rest }));
    try expectStrings("'it'\\'''\\''s'", try shellQuote(ctx, "it''s"));
}
