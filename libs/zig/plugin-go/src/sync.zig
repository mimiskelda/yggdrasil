const std = @import("std");
const Allocator = std.mem.Allocator;
const go_mod = @import("go_mod.zig");
const go_source = @import("go_source.zig");
const deps_map = @import("deps_map.zig");
const path = @import("path.zig");

pub const file_globs = [_][]const u8{ "**/*.go", "**/go.mod", "**/go.sum", "**/go.work", "**/go.work.sum" };

pub const workspace_target = "go-workspace";

const reserved = [_][]const u8{ "test", "vet", "fmt", "fmt-check", workspace_target, "go-deps", "go-deps-check" };

pub const File = struct {
    path: []const u8,
    contents: []const u8,
};

pub const Store = struct {
    name: []const u8,
    lockfile: []const u8,
    lockfiles: ?[]const []const u8 = null,
};

pub const Dep = union(enum) {
    import: []const u8,
    target: struct { dir: []const u8, name: []const u8 },
};

pub const Attr = struct {
    key: []const u8,
    value: []const u8,
};

pub const Target = struct {
    dir: []const u8,
    rule: []const u8,
    name: []const u8,
    srcs: []const []const u8 = &.{},
    globs: []const []const u8 = &.{},
    files: ?[]const []const u8 = null,
    provides: []const []const u8 = &.{},
    deps: []const Dep = &.{},
    attrs: []const Attr = &.{},
};

pub const Error = error{InvalidInput} || Allocator.Error;

const Scanned = struct {
    name: []const u8,
    source: go_source.Source,
};

const RootPackages = struct {
    root: deps_map.Root,
};

const PackageFiles = struct {
    dir: []const u8,
    module_dir: []const u8,
    names: []const []const u8,
};

pub fn isGoFile(p: []const u8) bool {
    const base = path.basename(p);
    return std.mem.endsWith(u8, base, ".go") and base.len > 3 and base[0] != '.' and base[0] != '_' and !path.ignoredDir(path.dirname(p));
}

pub fn resolve(a: Allocator, files: []const File, stores: []const Store, message: *[]const u8) Error![]const Target {
    var fm: deps_map.FileMap = .empty;
    for (files) |f| {
        if (!path.ignoredDir(path.dirname(f.path))) try fm.put(a, f.path, f.contents);
    }

    var modules: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (files) |f| {
        if (!std.mem.eql(u8, path.basename(f.path), "go.mod") or path.ignoredDir(path.dirname(f.path))) continue;
        const mod = try go_mod.parse(a, f.path, f.contents, message);
        try modules.put(a, path.dirname(f.path), mod.module);
    }

    var root_of: std.StringHashMapUnmanaged([]const u8) = .empty;
    var roots: std.StringArrayHashMapUnmanaged(*RootPackages) = .empty;
    for (files) |f| {
        if (!std.mem.eql(u8, path.basename(f.path), "go.work") or path.ignoredDir(path.dirname(f.path))) continue;
        const dir = path.dirname(f.path);
        const r = try deps_map.root(a, &fm, dir, message);
        for (r.modules) |m| {
            if (root_of.get(m)) |other| {
                message.* = try std.fmt.allocPrint(a, "the module at {s} is used by both {s} and {s}", .{ deps_map.describe(m), try path.join(a, other, "go.work"), f.path });
                return error.InvalidInput;
            }
            try root_of.put(a, m, dir);
        }
        try addRoot(a, &roots, r);
    }
    for (files) |f| {
        if (!std.mem.eql(u8, path.basename(f.path), "go.mod") or path.ignoredDir(path.dirname(f.path))) continue;
        const dir = path.dirname(f.path);
        if (root_of.contains(dir)) continue;
        try root_of.put(a, dir, dir);
        try addRoot(a, &roots, try deps_map.root(a, &fm, dir, message));
    }

    var by_dir: std.StringArrayHashMapUnmanaged(std.ArrayList(File)) = .empty;
    for (files) |f| {
        if (!isGoFile(f.path)) continue;
        if (nearestModule(&modules, path.dirname(f.path)) == null) continue;
        const entry = try by_dir.getOrPut(a, path.dirname(f.path));
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(a, f);
    }

    var out: std.ArrayList(Target) = .empty;
    var package_files: std.ArrayList(PackageFiles) = .empty;
    for (by_dir.keys(), by_dir.values()) |dir, dir_files| {
        var all: std.ArrayList(Scanned) = .empty;
        var non_test: std.ArrayList(Scanned) = .empty;
        var package_name: ?[]const u8 = null;
        var package_file: []const u8 = "";
        for (dir_files.items) |f| {
            const source = try go_source.scan(a, f.path, f.contents, message);
            if (!source.satisfiable) continue;
            const s: Scanned = .{ .name = path.basename(f.path), .source = source };
            try all.append(a, s);
            if (std.mem.endsWith(u8, s.name, "_test.go")) continue;
            try non_test.append(a, s);
            if (package_name) |n| {
                if (!std.mem.eql(u8, n, source.package)) {
                    message.* = try std.fmt.allocPrint(a, "{s}: found packages {s} ({s}) and {s} ({s})", .{ dir, n, package_file, source.package, s.name });
                    return error.InvalidInput;
                }
            } else {
                package_name = source.package;
                package_file = s.name;
            }
        }
        if (all.items.len == 0) continue;

        const module_dir = nearestModule(&modules, dir).?;
        const module = modules.get(module_dir).?;
        const root_dir = root_of.get(module_dir).?;
        var names: std.ArrayList([]const u8) = .empty;
        for (all.items) |s| try names.append(a, s.name);
        try package_files.append(a, .{ .dir = dir, .module_dir = module_dir, .names = names.items });

        const ws: Dep = .{ .target = .{ .dir = root_dir, .name = workspace_target } };
        if (package_name) |pkg| {
            const sub = path.under(module_dir, dir).?;
            const import_path = try path.join(a, module, sub);
            const binary = std.mem.eql(u8, pkg, "main");
            var name = path.basename(import_path);
            for (reserved) |r| {
                if (std.mem.eql(u8, name, r)) {
                    name = try std.mem.concat(a, u8, &.{ name, if (binary) "-bin" else "-lib" });
                    break;
                }
            }
            var t = try fileTarget(a, dir, if (binary) "go_binary" else "go_library", name, non_test.items, ws, true);
            t.provides = try a.dupe([]const u8, &.{import_path});
            try out.append(a, t);
        }
        var has_tests = false;
        for (all.items) |s| {
            if (std.mem.endsWith(u8, s.name, "_test.go")) has_tests = true;
        }
        if (has_tests) try out.append(a, try fileTarget(a, dir, "go_test", "test", all.items, ws, true));
        try out.append(a, try fileTarget(a, dir, "go_vet", "vet", all.items, ws, true));
        try out.append(a, try fileTarget(a, dir, "go_fmt", "fmt", all.items, null, false));
        try out.append(a, try fileTarget(a, dir, "go_fmt_check", "fmt-check", all.items, null, false));
    }

    for (roots.values()) |rp| {
        const r = rp.root;
        const ws_dep = try a.dupe(Dep, &.{.{ .target = .{ .dir = r.dir, .name = workspace_target } }});
        try out.append(a, .{
            .dir = r.dir,
            .rule = "go_workspace",
            .name = workspace_target,
            .srcs = r.inputs,
            .files = r.inputs,
            .attrs = try storeAttrs(a, r, stores, message),
        });
        var globs: std.ArrayList([]const u8) = .empty;
        var rel_files: std.ArrayList([]const u8) = .empty;
        for (package_files.items) |pf| {
            const own = std.mem.eql(u8, root_of.get(pf.module_dir).?, r.dir);
            if (!own and !contains(r.replace_dirs, pf.module_dir)) continue;
            const rel = path.under(r.dir, pf.dir) orelse continue;
            try globs.append(a, try path.join(a, rel, "*.go"));
            for (pf.names) |n| try rel_files.append(a, try path.join(a, rel, n));
        }
        const go_globs = try path.sortedUnique(a, globs.items);
        const go_files = try path.sortedUnique(a, rel_files.items);
        try out.append(a, .{ .dir = r.dir, .rule = "go_deps", .name = "go-deps", .globs = go_globs, .files = go_files, .deps = ws_dep });
        var check_files: std.ArrayList([]const u8) = .empty;
        try check_files.append(a, deps_map.name);
        try check_files.appendSlice(a, go_files);
        try out.append(a, .{
            .dir = r.dir,
            .rule = "go_deps_check",
            .name = "go-deps-check",
            .srcs = try a.dupe([]const u8, &.{deps_map.name}),
            .globs = go_globs,
            .files = try path.sortedUnique(a, check_files.items),
            .deps = ws_dep,
        });
    }

    std.mem.sort(Target, out.items, {}, targetLessThan);
    return out.items;
}

fn targetLessThan(_: void, x: Target, y: Target) bool {
    return std.mem.lessThan(u8, x.dir, y.dir);
}

fn addRoot(a: Allocator, roots: *std.StringArrayHashMapUnmanaged(*RootPackages), r: deps_map.Root) Allocator.Error!void {
    const rp = try a.create(RootPackages);
    rp.* = .{ .root = r };
    try roots.put(a, r.dir, rp);
}

fn nearestModule(modules: *const std.StringHashMapUnmanaged([]const u8), dir: []const u8) ?[]const u8 {
    var d = dir;
    while (true) {
        if (modules.contains(d)) return d;
        if (d.len == 0) return null;
        d = path.dirname(d);
    }
}

fn fileTarget(a: Allocator, dir: []const u8, rule: []const u8, name: []const u8, scanned: []const Scanned, ws: ?Dep, embeds: bool) Allocator.Error!Target {
    var srcs: std.ArrayList([]const u8) = .empty;
    var globs: std.ArrayList([]const u8) = .empty;
    var imports: std.ArrayList([]const u8) = .empty;
    for (scanned) |s| {
        try srcs.append(a, s.name);
        if (embeds) for (s.source.embeds) |pattern| {
            const p = std.mem.cutPrefix(u8, pattern, "all:") orelse pattern;
            try globs.append(a, p);
            try globs.append(a, try std.mem.concat(a, u8, &.{ p, "/**" }));
        };
        for (s.source.imports) |imp| {
            if (!std.mem.eql(u8, imp, "C")) try imports.append(a, imp);
        }
    }
    const sorted_srcs = try path.sortedUnique(a, srcs.items);
    var deps: std.ArrayList(Dep) = .empty;
    if (ws) |w| {
        try deps.append(a, w);
        for (try path.sortedUnique(a, imports.items)) |imp| try deps.append(a, .{ .import = imp });
    }
    return .{
        .dir = dir,
        .rule = rule,
        .name = name,
        .srcs = sorted_srcs,
        .globs = try path.sortedUnique(a, globs.items),
        .files = if (globs.items.len == 0) sorted_srcs else null,
        .deps = deps.items,
    };
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| {
        if (std.mem.eql(u8, x, item)) return true;
    }
    return false;
}

pub fn storeAttrs(a: Allocator, r: deps_map.Root, stores: []const Store, message: *[]const u8) Error![]const Attr {
    var locks: std.ArrayList([]const u8) = .empty;
    for (r.inputs) |input| {
        const base = path.basename(input);
        if (std.mem.eql(u8, base, "go.sum") or std.mem.eql(u8, base, "go.work.sum")) try locks.append(a, try path.join(a, r.dir, input));
    }
    var found: ?Store = null;
    var found_list: []const []const u8 = &.{};
    for (stores) |s| {
        const list = s.lockfiles orelse try a.dupe([]const u8, &.{s.lockfile});
        for (locks.items) |l| {
            if (!contains(list, l)) continue;
            if (found) |prev| {
                message.* = try std.fmt.allocPrint(a, "the Go workspace at {s} is pinned by both store \"{s}\" and store \"{s}\"; list its lock files in one store", .{ deps_map.describe(r.dir), prev.name, s.name });
                return error.InvalidInput;
            }
            found = s;
            found_list = list;
            break;
        }
    }
    const s = found orelse return &.{};
    for (locks.items) |l| {
        if (!contains(found_list, l)) {
            message.* = try std.fmt.allocPrint(a, "store \"{s}\" must list \"{s}\": the Go workspace at {s} pins modules in it", .{ s.name, l, deps_map.describe(r.dir) });
            return error.InvalidInput;
        }
    }
    return a.dupe(Attr, &.{.{ .key = "store", .value = s.name }});
}
