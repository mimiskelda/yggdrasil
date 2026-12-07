const std = @import("std");
const Allocator = std.mem.Allocator;
const kdl = @import("kdl");
const hcl = @import("hcl.zig");

pub const rule = "terraform_module";
pub const root_name = "root";

pub const file_globs = [_][]const u8{ "**/BUILD.kdl", "**/*.tf", "**/*.tofu", "**/*.tf.json", "**/*.tofu.json" };

const extensions = [_][]const u8{ ".tf", ".tofu", ".tf.json", ".tofu.json" };

pub const File = struct {
    path: []const u8,
    contents: []const u8,
};

pub const Dep = union(enum) {
    import: []const u8,
    target: struct { dir: []const u8, name: []const u8 },
};

pub const Package = struct {
    dir: []const u8,
    rule: []const u8 = rule,
    name: []const u8,
    srcs: []const []const u8 = &.{},
    globs: []const []const u8,
    files: []const []const u8,
    provides: []const []const u8 = &.{},
    deps: []const Dep,
};

pub const Error = error{InvalidInput} || Allocator.Error;

const Module = struct {
    dir: []const u8,
    name: []const u8 = "",
    sources: std.ArrayList(File) = .empty,
};

pub fn resolve(a: Allocator, files: []const File, message: *[]const u8) Error![]const Package {
    var by_dir: std.StringArrayHashMapUnmanaged(*Module) = .empty;
    var builds: std.StringHashMapUnmanaged(File) = .empty;
    for (files) |f| {
        const dir = dirname(f.path);
        if (std.mem.eql(u8, basename(f.path), "BUILD.kdl")) {
            try builds.put(a, dir, f);
        } else if (extensionOf(f.path) != null) {
            const entry = try by_dir.getOrPut(a, dir);
            if (!entry.found_existing) {
                entry.value_ptr.* = try a.create(Module);
                entry.value_ptr.*.* = .{ .dir = dir };
            }
            try entry.value_ptr.*.sources.append(a, f);
        }
    }

    for (by_dir.values()) |m| m.name = try targetName(a, m.dir, builds.get(m.dir), message);

    var out: std.ArrayList(Package) = .empty;
    for (by_dir.values()) |m| {
        var names: std.ArrayList([]const u8) = .empty;
        var globs: std.ArrayList([]const u8) = .empty;
        var deps: std.ArrayList([]const u8) = .empty;
        for (m.sources.items) |f| {
            const name = basename(f.path);
            try names.append(a, name);
            try globs.append(a, try std.mem.concat(a, u8, &.{ "*", extensionOf(name).? }));
            const found = if (std.mem.endsWith(u8, name, ".json"))
                hcl.jsonModules(a, f.contents) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidJson => return fail(a, message, "{s}: not valid JSON", .{f.path}),
                }
            else
                try hcl.modules(a, f.contents);
            for (found) |call| {
                const dir = try localModule(a, m.dir, call.source orelse continue) orelse continue;
                if (std.mem.eql(u8, dir, m.dir) or !by_dir.contains(dir)) continue;
                try deps.append(a, dir);
            }
        }
        var targets: std.ArrayList(Dep) = .empty;
        for (try sortedUnique(a, deps.items)) |dir| try targets.append(a, .{ .target = .{ .dir = dir, .name = by_dir.get(dir).?.name } });
        try out.append(a, .{
            .dir = m.dir,
            .name = m.name,
            .globs = try sortedUnique(a, globs.items),
            .files = try sortedUnique(a, names.items),
            .deps = targets.items,
        });
    }
    std.mem.sort(Package, out.items, {}, struct {
        fn lt(_: void, x: Package, y: Package) bool {
            return std.mem.lessThan(u8, x.dir, y.dir);
        }
    }.lt);
    return out.items;
}

pub fn localModule(a: Allocator, dir: []const u8, source: []const u8) Allocator.Error!?[]const u8 {
    if (!std.mem.startsWith(u8, source, "./") and !std.mem.startsWith(u8, source, "../")) return null;
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, dir, '/');
    while (it.next()) |p| if (p.len > 0) try parts.append(a, p);
    it = std.mem.splitScalar(u8, source, '/');
    while (it.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..")) {
            if (parts.pop() == null) return null;
        } else try parts.append(a, p);
    }
    return try std.mem.join(a, "/", parts.items);
}

fn targetName(a: Allocator, dir: []const u8, build: ?File, message: *[]const u8) Error![]const u8 {
    const default = if (dir.len == 0) root_name else basename(dir);
    const f = build orelse return default;
    const doc = kdl.parse(a, f.contents) catch return fail(a, message, "{s}: not valid KDL", .{f.path});
    var first: ?[]const u8 = null;
    for (doc.nodes) |node| {
        if (!std.mem.eql(u8, node.name, rule) or node.args.len == 0) continue;
        const name = node.args[0].asString() orelse continue;
        if (std.mem.eql(u8, name, default)) return name;
        if (first == null) first = name;
    }
    return first orelse default;
}

fn extensionOf(path: []const u8) ?[]const u8 {
    const name = basename(path);
    var found: ?[]const u8 = null;
    for (extensions) |ext| {
        if (name.len > ext.len and std.mem.endsWith(u8, name, ext) and (found == null or ext.len > found.?.len)) found = ext;
    }
    return found;
}

fn fail(a: Allocator, message: *[]const u8, comptime fmt: []const u8, args: anytype) Error {
    message.* = try std.fmt.allocPrint(a, fmt, args);
    return error.InvalidInput;
}

fn dirname(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |s| path[0..s] else "";
}

fn basename(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |s| path[s + 1 ..] else path;
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

fn sortedUnique(a: Allocator, items: [][]const u8) Allocator.Error![]const []const u8 {
    std.mem.sort([]const u8, items, {}, lessThan);
    var out: std.ArrayList([]const u8) = .empty;
    for (items) |s| {
        if (out.items.len == 0 or !std.mem.eql(u8, out.items[out.items.len - 1], s)) try out.append(a, s);
    }
    return out.items;
}
