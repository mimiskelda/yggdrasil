const std = @import("std");
const Allocator = std.mem.Allocator;
const sdk = @import("sindri_plugin");
const go_mod = @import("go_mod.zig");
const go_source = @import("go_source.zig");
const go_root = @import("go_root.zig");
const embed = @import("embed.zig");
const kdl = @import("kdl");
const path = @import("path.zig");

pub const file_globs = [_][]const u8{ "**/*.go", "**/go.mod", "**/go.sum", "**/go.work", "**/go.work.sum", "**/BUILD.kdl" };

pub const path_globs = [_][]const u8{"**"};

pub const workspace_target = "go-workspace";

const workspace_rule = "go_workspace";
const third_party_rule = "go_third_party";
const library_rule = "go_library";
const binary_rule = "go_binary";

const Companion = struct {
    rule: []const u8,
    name: []const u8,
    when: []const u8,
    reads_deps: bool,
    tests_only: bool = false,
};

const companions = [_]Companion{
    .{ .rule = "go_test", .name = "test", .when = "every package with _test.go files", .reads_deps = true, .tests_only = true },
    .{ .rule = "go_vet", .name = "vet", .when = "every package", .reads_deps = true },
    .{ .rule = "go_fmt", .name = "fmt", .when = "every package", .reads_deps = false },
    .{ .rule = "go_fmt_check", .name = "fmt-check", .when = "every package", .reads_deps = false },
};

const rules = [_]sdk.sync.Rule{
    .{ .rule = workspace_rule, .kind = .required, .name = workspace_target, .when = "every go.work, and every go.mod outside one; every Go target depends on it" },
    .{ .rule = third_party_rule, .kind = .required, .when = "every third-party package a Go workspace's packages import, in the workspace root, named after its import path" },
    .{ .rule = library_rule, .kind = .required, .when = "every Go package other than main, named after its import path, and every other go_library its BUILD.kdl has" },
    .{ .rule = binary_rule, .kind = .default, .when = "every main package, named after its import path, and every other go_binary its BUILD.kdl has" },
} ++ companionRules();

fn companionRules() [companions.len]sdk.sync.Rule {
    var out: [companions.len]sdk.sync.Rule = undefined;
    for (companions, &out) |c, *r| r.* = .{ .rule = c.rule, .kind = .default, .name = c.name, .when = c.when ++ ", and every other " ++ c.rule ++ " its BUILD.kdl has" };
    return out;
}

pub const declaration: sdk.sync.Declaration = .{ .files = &file_globs, .paths = &path_globs, .rules = &rules };

const reserved = blk: {
    var names: [companions.len + 1][]const u8 = undefined;
    for (companions, names[0..companions.len]) |c, *n| n.* = c.name;
    names[companions.len] = workspace_target;
    break :blk names;
};

pub const File = struct {
    path: []const u8,
    contents: []const u8,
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

pub fn isGoFile(p: []const u8) bool {
    const base = path.basename(p);
    return std.mem.endsWith(u8, base, ".go") and base.len > 3 and base[0] != '.' and base[0] != '_' and !path.ignoredDir(path.dirname(p));
}

pub fn resolve(a: Allocator, files: []const File, paths: ?[]const []const u8, skips: sdk.sync.Skips, message: *[]const u8) Error![]const Target {
    var fm: go_root.FileMap = .empty;
    var builds: std.StringHashMapUnmanaged(File) = .empty;
    for (files) |f| {
        if (std.mem.eql(u8, path.basename(f.path), "BUILD.kdl")) {
            try builds.put(a, path.dirname(f.path), f);
            continue;
        }
        if (!path.ignoredDir(path.dirname(f.path))) try fm.put(a, f.path, f.contents);
    }

    var modules: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (files) |f| {
        if (!std.mem.eql(u8, path.basename(f.path), "go.mod") or path.ignoredDir(path.dirname(f.path))) continue;
        const mod = try go_mod.parse(a, f.path, f.contents, message);
        try modules.put(a, path.dirname(f.path), mod.module);
    }

    var module_list: std.ArrayList([]const u8) = .empty;
    var module_it = modules.valueIterator();
    while (module_it.next()) |m| try module_list.append(a, m.*);
    const module_paths = module_list.items;

    var root_of: std.StringHashMapUnmanaged([]const u8) = .empty;
    var roots: std.StringArrayHashMapUnmanaged(go_root.Root) = .empty;
    for (files) |f| {
        if (!std.mem.eql(u8, path.basename(f.path), "go.work") or path.ignoredDir(path.dirname(f.path))) continue;
        const dir = path.dirname(f.path);
        const r = try go_root.root(a, &fm, dir, message);
        for (r.modules) |m| {
            if (root_of.get(m)) |other| {
                message.* = try std.fmt.allocPrint(a, "the module at {s} is used by both {s} and {s}", .{ go_root.describe(m), try path.join(a, other, "go.work"), f.path });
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
        try addRoot(a, &roots, try go_root.root(a, &fm, dir, message));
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
    var third_party: std.StringArrayHashMapUnmanaged(std.StringArrayHashMapUnmanaged(void)) = .empty;
    for (roots.keys()) |r| try third_party.put(a, r, .empty);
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

        const ws: Dep = .{ .target = .{ .dir = root_dir, .name = workspace_target } };
        const embeds = for (all.items) |s| {
            if (s.source.embeds.len > 0) break true;
        } else false;
        const listing: ?embed.Listing = if (paths) |p| (if (embeds) try listingOf(a, dir, p) else .{ .paths = &.{} }) else null;
        var derived: std.ArrayList([]const u8) = .empty;
        const root_imports = third_party.getPtr(root_dir).?;
        for (all.items) |s| for (s.source.imports) |imp| {
            if (isThirdParty(imp, module_paths)) try root_imports.put(a, imp, {});
        };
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
            var t = try fileTarget(a, dir, if (binary) binary_rule else library_rule, name, non_test.items, ws, listing, true);
            t.provides = try a.dupe([]const u8, &.{import_path});
            try out.append(a, t);
            try derived.append(a, name);
        }
        var has_tests = false;
        for (all.items) |s| {
            if (std.mem.endsWith(u8, s.name, "_test.go")) has_tests = true;
        }
        for (companions) |c| {
            if (c.tests_only and !has_tests) continue;
            try out.append(a, try fileTarget(a, dir, c.rule, c.name, all.items, if (c.reads_deps) ws else null, listing, c.reads_deps));
            try derived.append(a, c.name);
        }
        const build = builds.get(dir) orelse continue;
        for (try existingTargets(a, build, message)) |e| {
            if (containsStr(derived.items, e.name)) continue;
            const is_package = std.mem.eql(u8, e.rule, library_rule) or std.mem.eql(u8, e.rule, binary_rule);
            if (is_package and package_name == null) continue;
            const reads_deps = for (companions) |c| {
                if (std.mem.eql(u8, c.rule, e.rule)) break c.reads_deps;
            } else true;
            try out.append(a, try fileTarget(a, dir, e.rule, e.name, if (is_package) non_test.items else all.items, if (reads_deps) ws else null, listing, reads_deps));
        }
    }

    var third_party_names: std.StringHashMapUnmanaged(Dep) = .empty;
    for (roots.values(), third_party.values()) |r, imports| {
        var used: std.StringHashMapUnmanaged(void) = .empty;
        try used.put(a, workspace_target, {});
        for (out.items) |t| {
            if (std.mem.eql(u8, t.dir, r.dir)) try used.put(a, t.name, {});
        }
        const sorted = try path.sortedUnique(a, imports.keys());
        var ws_deps: std.ArrayList(Dep) = .empty;
        var third_party_targets: std.ArrayList(Target) = .empty;
        for (sorted) |imp| {
            const name = try uniqueName(a, &used, try targetName(a, imp));
            try third_party_names.put(a, try label(a, r.dir, imp), .{ .target = .{ .dir = r.dir, .name = name } });
            try third_party_targets.append(a, .{
                .dir = r.dir,
                .rule = third_party_rule,
                .name = name,
                .files = &.{},
                .attrs = try a.dupe(Attr, &.{.{ .key = "importpath", .value = imp }}),
            });
        }
        std.mem.sort(Target, third_party_targets.items, {}, nameLessThan);
        for (third_party_targets.items) |t| try ws_deps.append(a, .{ .target = .{ .dir = t.dir, .name = t.name } });
        try out.append(a, .{
            .dir = r.dir,
            .rule = workspace_rule,
            .name = workspace_target,
            .srcs = r.inputs,
            .files = r.inputs,
            .deps = ws_deps.items,
        });
        try out.appendSlice(a, third_party_targets.items);
    }

    for (out.items) |*t| {
        if (t.deps.len == 0 or std.mem.eql(u8, t.rule, workspace_rule)) continue;
        const root_dir = t.deps[0].target.dir;
        const deps = try a.dupe(Dep, t.deps);
        for (deps) |*d| switch (d.*) {
            .import => |imp| if (third_party_names.get(try label(a, root_dir, imp))) |dep| {
                d.* = dep;
            },
            .target => {},
        };
        t.deps = deps;
    }

    std.mem.sort(Target, out.items, {}, targetLessThan);
    return withoutSkipped(a, out.items, skips);
}

fn withoutSkipped(a: Allocator, targets: []const Target, skips: sdk.sync.Skips) Allocator.Error![]const Target {
    var skipped: std.StringHashMapUnmanaged(void) = .empty;
    for (targets) |t| {
        if (skips.has(t.rule, t.dir)) try skipped.put(a, try label(a, t.dir, t.name), {});
    }
    if (skipped.count() == 0) return targets;
    var kept: std.ArrayList(Target) = .empty;
    for (targets) |t| {
        if (skipped.contains(try label(a, t.dir, t.name))) continue;
        var deps: std.ArrayList(Dep) = .empty;
        for (t.deps) |d| switch (d) {
            .target => |x| if (!skipped.contains(try label(a, x.dir, x.name))) try deps.append(a, d),
            .import => try deps.append(a, d),
        };
        var copy = t;
        copy.deps = deps.items;
        try kept.append(a, copy);
    }
    return kept.items;
}

fn label(a: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(a, u8, &.{ dir, ":", name });
}

fn nameLessThan(_: void, x: Target, y: Target) bool {
    return std.mem.lessThan(u8, x.name, y.name);
}

fn isThirdParty(imp: []const u8, module_paths: []const []const u8) bool {
    if (std.mem.eql(u8, imp, "C")) return false;
    const first = imp[0 .. std.mem.findScalar(u8, imp, '/') orelse imp.len];
    if (std.mem.findScalar(u8, first, '.') == null) return false;
    for (module_paths) |m| {
        if (path.under(m, imp) != null) return false;
    }
    return true;
}

fn targetName(a: Allocator, imp: []const u8) Allocator.Error![]const u8 {
    const name = try a.dupe(u8, imp);
    for (name) |*c| {
        if (c.* == '/' or c.* == ':' or c.* == '\\') c.* = '_';
    }
    return name;
}

fn uniqueName(a: Allocator, used: *std.StringHashMapUnmanaged(void), base: []const u8) Allocator.Error![]const u8 {
    var name = base;
    var n: usize = 2;
    while (used.contains(name)) : (n += 1) name = try std.fmt.allocPrint(a, "{s}-{d}", .{ base, n });
    try used.put(a, name, {});
    return name;
}

fn targetLessThan(_: void, x: Target, y: Target) bool {
    return std.mem.lessThan(u8, x.dir, y.dir);
}

fn addRoot(a: Allocator, roots: *std.StringArrayHashMapUnmanaged(go_root.Root), r: go_root.Root) Allocator.Error!void {
    try roots.put(a, r.dir, r);
}

fn nearestModule(modules: *const std.StringHashMapUnmanaged([]const u8), dir: []const u8) ?[]const u8 {
    var d = dir;
    while (true) {
        if (modules.contains(d)) return d;
        if (d.len == 0) return null;
        d = path.dirname(d);
    }
}

const Existing = struct { rule: []const u8, name: []const u8 };

const go_rules = [_][]const u8{ library_rule, binary_rule } ++ blk: {
    var names: [companions.len][]const u8 = undefined;
    for (companions, &names) |c, *n| n.* = c.rule;
    break :blk names;
};

fn existingTargets(a: Allocator, build: File, message: *[]const u8) Error![]const Existing {
    const doc = kdl.parse(a, build.contents) catch {
        message.* = try std.fmt.allocPrint(a, "{s}: not valid KDL", .{build.path});
        return error.InvalidInput;
    };
    var found: std.ArrayList(Existing) = .empty;
    for (doc.nodes) |node| {
        if (!containsStr(&go_rules, node.name) or node.args.len == 0) continue;
        if (node.args[0].asString()) |n| try found.append(a, .{ .rule = node.name, .name = n });
    }
    return found.items;
}

fn containsStr(items: []const []const u8, s: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, s)) return true;
    }
    return false;
}

fn listingOf(a: Allocator, dir: []const u8, paths: []const []const u8) Allocator.Error!embed.Listing {
    var rels: std.ArrayList([]const u8) = .empty;
    var nested: std.ArrayList([]const u8) = .empty;
    for (paths) |p| {
        const rel = path.under(dir, p) orelse continue;
        if (rel.len == 0) continue;
        try rels.append(a, rel);
        if (std.mem.eql(u8, path.basename(rel), "go.mod") and path.dirname(rel).len > 0) try nested.append(a, path.dirname(rel));
    }
    return .{ .paths = rels.items, .modules = nested.items };
}

fn fileTarget(a: Allocator, dir: []const u8, rule: []const u8, name: []const u8, scanned: []const Scanned, ws: ?Dep, listing: ?embed.Listing, embeds: bool) Allocator.Error!Target {
    var srcs: std.ArrayList([]const u8) = .empty;
    var globs: std.ArrayList([]const u8) = .empty;
    var owned: std.ArrayList([]const u8) = .empty;
    var imports: std.ArrayList([]const u8) = .empty;
    for (scanned) |s| {
        try srcs.append(a, s.name);
        try owned.append(a, s.name);
        if (embeds) for (s.source.embeds) |pattern| {
            if (listing) |l| {
                const m = try embed.resolve(a, pattern, l);
                try owned.appendSlice(a, m.files);
                try srcs.appendSlice(a, m.literals);
                try globs.appendSlice(a, m.globs);
                continue;
            }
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
        .files = if (listing != null or globs.items.len == 0) try path.sortedUnique(a, owned.items) else null,
        .deps = deps.items,
    };
}
