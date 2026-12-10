const std = @import("std");
const Allocator = std.mem.Allocator;
const kdl = @import("kdl");
const scan = @import("scan.zig");
const sdk = @import("sindri_plugin");
const glob = sdk.glob;
const sync = sdk.sync;

pub const rule = "ts_library";

pub const workspace_rule = "bun_workspace";
pub const workspace_target = "bun-workspace";

const workspace_files = [_][]const u8{ "package.json", "bun.lock", "bunfig.toml" };

pub const file_globs = [_][]const u8{ "**/package.json", "**/bun.lock", "**/bunfig.toml", "**/BUILD.kdl", "**/tsconfig*.json", "**/*.ts", "**/*.tsx", "**/*.mts", "**/*.cts" };

pub const declaration: sync.Declaration = .{ .files = &file_globs, .rules = &.{
    .{ .rule = workspace_rule, .kind = .required, .name = workspace_target, .when = "every directory with a bun.lock: the Bun workspace root, whose bun.lock defines the package store" },
    .{ .rule = rule, .kind = .required, .when = "every directory with a package.json, and every directory whose BUILD.kdl has a ts_library that owns TypeScript sources" },
    .{ .rule = sync.any_rule, .kind = .existing, .when = "an existing target whose srcs or entry_point name TypeScript sources no ts_library owns: its deps" },
} };

const source_extensions = [_][]const u8{ ".ts", ".tsx", ".mts", ".cts" };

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
    srcs: []const []const u8,
    globs: []const []const u8,
    files: ?[]const []const u8 = null,
    provides: []const []const u8,
    deps: []const Dep,
};

const Library = struct {
    name: []const u8,
    srcs: []const []const u8,
    globs: []const Glob,

    fn lists(self: Library, rel: []const u8) bool {
        for (self.srcs) |s| if (std.mem.eql(u8, s, rel)) return true;
        for (self.globs) |g| if (g.matches(rel)) return true;
        return false;
    }

    fn excludes(self: Library, rel: []const u8) bool {
        for (self.globs) |g| {
            for (g.patterns) |p| if (glob.match(p, rel) and !g.matches(rel)) return true;
        }
        return false;
    }
};

const Target = struct {
    dir: []const u8,
    rule: []const u8,
    name: []const u8,
    srcs: []const []const u8,
    globs: []const Glob,
    entry_points: []const []const u8,
    sources: std.ArrayList(File) = .empty,

    fn names(self: Target, path: []const u8) bool {
        if (self.dir.len > 0 and !(std.mem.startsWith(u8, path, self.dir) and path.len > self.dir.len and path[self.dir.len] == '/')) return false;
        const rel = relative(self.dir, path);
        for (self.srcs) |s| if (std.mem.eql(u8, s, rel)) return true;
        for (self.entry_points) |e| if (std.mem.eql(u8, e, rel)) return true;
        for (self.globs) |g| if (g.matches(rel)) return true;
        return false;
    }
};

const Glob = struct {
    patterns: []const []const u8,
    excludes: []const []const u8,

    fn matches(self: Glob, rel: []const u8) bool {
        for (self.excludes) |e| if (glob.match(e, rel)) return false;
        for (self.patterns) |p| if (glob.match(p, rel)) return true;
        return false;
    }
};

const Candidate = struct {
    dir: []const u8,
    manifest: bool = false,
    package_name: ?[]const u8 = null,
    libraries: []const Library = &.{},
    entry_points: []const []const u8 = &.{},
    configs: std.ArrayList([]const u8) = .empty,
    sources: std.ArrayList(File) = .empty,
    foreign: std.ArrayList([]const u8) = .empty,

    fn library(self: Candidate) ?Library {
        for (self.libraries) |l| if (std.mem.eql(u8, l.name, basename(self.dir))) return l;
        var found: ?Library = null;
        for (self.libraries) |l| {
            if (l.globs.len == 0) continue;
            if (found != null) return null;
            found = l;
        }
        return found;
    }

    fn libraryName(self: Candidate) []const u8 {
        return if (self.library()) |l| l.name else basename(self.dir);
    }

    fn owns(self: Candidate, path: []const u8) bool {
        const rel = relative(self.dir, path);
        if (self.library()) |lib| {
            if (lib.lists(rel)) return true;
            if (lib.excludes(rel)) return false;
        }
        if (!isSource(path)) return false;
        for (self.entry_points) |e| if (std.mem.eql(u8, e, rel)) return false;
        return true;
    }
};

pub const Error = error{InvalidInput} || Allocator.Error;

pub fn resolve(a: Allocator, files: []const File, skips: sync.Skips, message: *[]const u8) Error![]const Package {
    var by_dir: std.StringHashMapUnmanaged(*Candidate) = .empty;
    var order: std.ArrayList(*Candidate) = .empty;
    var others: std.ArrayList(*Target) = .empty;

    for (files) |f| {
        const name = basename(f.path);
        if (std.mem.eql(u8, name, "package.json")) {
            const manifest = parseManifest(a, f.contents) catch {
                message.* = try std.fmt.allocPrint(a, "{s}: not a valid package.json", .{f.path});
                return error.InvalidInput;
            };
            if (manifest.workspace_root or hasLockBeside(files, dirname(f.path))) continue;
            const c = try candidate(a, &by_dir, &order, dirname(f.path));
            c.manifest = true;
            c.package_name = manifest.name;
        } else if (std.mem.eql(u8, name, "BUILD.kdl")) {
            const build = parseBuild(a, f.contents) catch {
                message.* = try std.fmt.allocPrint(a, "{s}: not valid KDL", .{f.path});
                return error.InvalidInput;
            };
            for (build.targets) |t| {
                const target = try a.create(Target);
                target.* = t;
                target.dir = dirname(f.path);
                try others.append(a, target);
            }
            if (build.libraries.len == 0 and build.entry_points.len == 0) continue;
            const c = try candidate(a, &by_dir, &order, dirname(f.path));
            c.libraries = build.libraries;
            c.entry_points = build.entry_points;
        }
    }

    for (order.items) |c| {
        if (!c.manifest and c.library() == null) _ = by_dir.remove(c.dir);
    }

    for (files) |f| {
        const name = basename(f.path);
        if (std.mem.startsWith(u8, name, "tsconfig") and std.mem.endsWith(u8, name, ".json")) {
            if (nearest(&by_dir, f.path)) |c| try c.configs.append(a, relative(c.dir, f.path));
        } else if (isSource(name)) {
            const library = nearest(&by_dir, f.path);
            if (library) |c| {
                if (c.owns(f.path)) {
                    try c.sources.append(a, f);
                    continue;
                }
                try c.foreign.append(a, relative(c.dir, f.path));
            }
            for (others.items) |t| if (t.names(f.path)) try t.sources.append(a, f);
        }
    }

    var packages: std.ArrayList(*Candidate) = .empty;
    for (order.items) |c| {
        if (!c.manifest and (c.library() == null or c.sources.items.len == 0)) {
            _ = by_dir.remove(c.dir);
            continue;
        }
        try packages.append(a, c);
    }
    std.mem.sort(*Candidate, packages.items, {}, struct {
        fn lt(_: void, x: *Candidate, y: *Candidate) bool {
            return std.mem.lessThan(u8, x.dir, y.dir);
        }
    }.lt);

    const known = Known{ .by_dir = &by_dir, .files = files };
    var out: std.ArrayList(Package) = .empty;
    for (packages.items) |c| {
        const globs = try createdGlobs(a, c);
        const srcs = try createdSrcs(a, c, globs);
        var owned: std.ArrayList([]const u8) = .empty;
        try owned.appendSlice(a, srcs);
        for (c.sources.items) |f| try owned.append(a, relative(c.dir, f.path));
        try out.append(a, .{
            .dir = c.dir,
            .name = c.libraryName(),
            .srcs = srcs,
            .globs = globs,
            .files = try sortedUnique(a, owned.items),
            .provides = if (c.package_name) |n| try a.dupe([]const u8, &.{n}) else &.{},
            .deps = try depsOf(a, c, c.sources.items, known),
        });
    }
    for (others.items) |t| {
        if (t.sources.items.len == 0 or skips.has(t.rule, t.dir)) continue;
        try out.append(a, .{
            .dir = t.dir,
            .rule = t.rule,
            .name = t.name,
            .srcs = &.{},
            .globs = &.{},
            .provides = &.{},
            .deps = try depsOf(a, null, t.sources.items, known),
        });
    }
    for (files) |f| {
        if (!std.mem.eql(u8, basename(f.path), "bun.lock")) continue;
        try out.append(a, try workspaceTarget(a, dirname(f.path), known));
    }
    std.mem.sort(Package, out.items, {}, struct {
        fn lt(_: void, x: Package, y: Package) bool {
            switch (std.mem.order(u8, x.dir, y.dir)) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            }
            if (x.files != null and y.files == null) return true;
            if (x.files == null and y.files != null) return false;
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.lt);
    return out.items;
}

fn workspaceTarget(a: Allocator, dir: []const u8, known: Known) Allocator.Error!Package {
    var srcs: std.ArrayList([]const u8) = .empty;
    for (workspace_files) |name| {
        const path = if (dir.len == 0) name else try std.mem.concat(a, u8, &.{ dir, "/", name });
        if (known.exists(path)) try srcs.append(a, name);
    }
    return .{
        .dir = dir,
        .rule = workspace_rule,
        .name = workspace_target,
        .srcs = srcs.items,
        .globs = &.{},
        .files = srcs.items,
        .provides = &.{},
        .deps = &.{},
    };
}

const Known = struct {
    by_dir: *const std.StringHashMapUnmanaged(*Candidate),
    files: []const File,

    fn exists(self: Known, path: []const u8) bool {
        var lo: usize = 0;
        var hi: usize = self.files.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, self.files[mid].path, path)) {
                .eq => return true,
                .lt => lo = mid + 1,
                .gt => hi = mid,
            }
        }
        return false;
    }
};

fn depsOf(a: Allocator, self: ?*const Candidate, sources: []const File, known: Known) ![]const Dep {
    var imports: std.ArrayList([]const u8) = .empty;
    var targets: std.ArrayList([]const u8) = .empty;
    for (sources) |f| {
        for (try scan.specifiers(a, f.contents)) |spec| {
            if (std.mem.startsWith(u8, spec, "./") or std.mem.startsWith(u8, spec, "../")) {
                const path = resolveRelative(a, dirname(f.path), spec) catch continue;
                const file = try existingFile(a, known, path);
                const owner = nearest(known.by_dir, file) orelse continue;
                if (owner == self or !owner.owns(file)) continue;
                try targets.append(a, owner.dir);
            } else if (packageName(spec)) |name| {
                try imports.append(a, name);
            }
        }
    }
    var deps: std.ArrayList(Dep) = .empty;
    for (try sortedUnique(a, imports.items)) |name| try deps.append(a, .{ .import = name });
    for (try sortedUnique(a, targets.items)) |dir| {
        const owner = known.by_dir.get(dir).?;
        try deps.append(a, .{ .target = .{ .dir = dir, .name = owner.libraryName() } });
    }
    return deps.items;
}

fn existingFile(a: Allocator, known: Known, path: []const u8) ![]const u8 {
    if (known.exists(path)) return path;
    const js_to_ts = [_][2][]const u8{ .{ ".js", ".ts" }, .{ ".jsx", ".tsx" }, .{ ".mjs", ".mts" }, .{ ".cjs", ".cts" } };
    for (js_to_ts) |pair| {
        if (std.mem.endsWith(u8, path, pair[0])) {
            const ts = try std.mem.concat(a, u8, &.{ path[0 .. path.len - pair[0].len], pair[1] });
            if (known.exists(ts)) return ts;
        }
    }
    for (source_extensions) |ext| {
        const p = try std.mem.concat(a, u8, &.{ path, ext });
        if (known.exists(p)) return p;
        const index = try std.mem.concat(a, u8, &.{ path, "/index", ext });
        if (known.exists(index)) return index;
    }
    return path;
}

pub fn packageName(spec: []const u8) ?[]const u8 {
    if (spec.len == 0 or spec[0] == '#' or spec[0] == '/') return null;
    if (std.mem.indexOfScalar(u8, spec, ':') != null) return null;
    var end = std.mem.indexOfScalar(u8, spec, '/') orelse spec.len;
    if (spec[0] == '@') {
        if (end == spec.len) return null;
        end = std.mem.indexOfScalarPos(u8, spec, end + 1, '/') orelse spec.len;
    }
    const name = spec[0..end];
    if (std.mem.eql(u8, name, "bun")) return null;
    return name;
}

fn resolveRelative(a: Allocator, dir: []const u8, spec: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, dir, '/');
    while (it.next()) |p| if (p.len > 0) try parts.append(a, p);
    it = std.mem.splitScalar(u8, spec, '/');
    while (it.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..")) {
            if (parts.pop() == null) return error.OutsideWorkspace;
        } else try parts.append(a, p);
    }
    return std.mem.join(a, "/", parts.items);
}

fn createdSrcs(a: Allocator, c: *const Candidate, globs: []const []const u8) ![][]const u8 {
    var srcs: std.ArrayList([]const u8) = .empty;
    if (c.manifest) try srcs.append(a, "package.json");
    std.mem.sort([]const u8, c.configs.items, {}, lessThan);
    try srcs.appendSlice(a, c.configs.items);
    next: for (c.sources.items) |f| {
        const rel = relative(c.dir, f.path);
        for (globs) |g| if (glob.match(g, rel)) continue :next;
        try srcs.append(a, rel);
    }
    return srcs.items;
}

fn createdGlobs(a: Allocator, c: *const Candidate) ![]const []const u8 {
    var globs: std.ArrayList([]const u8) = .empty;
    next: for (c.sources.items) |f| {
        const rel = relative(c.dir, f.path);
        const ext = std.fs.path.extension(rel);
        const g = if (std.mem.indexOfScalar(u8, rel, '/')) |slash|
            try std.mem.concat(a, u8, &.{ rel[0..slash], "/**/*", ext })
        else
            try std.mem.concat(a, u8, &.{ "*", ext });
        for (c.foreign.items) |other| if (glob.match(g, other)) continue :next;
        try globs.append(a, g);
    }
    return sortedUnique(a, globs.items);
}

fn hasLockBeside(files: []const File, dir: []const u8) bool {
    for (files) |f| {
        if (std.mem.eql(u8, basename(f.path), "bun.lock") and std.mem.eql(u8, dirname(f.path), dir)) return true;
    }
    return false;
}

const Manifest = struct {
    name: ?[]const u8,
    workspace_root: bool,
};

fn parseManifest(a: Allocator, contents: []const u8) !Manifest {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a, contents, .{});
    if (value != .object) return error.NotAnObject;
    const name = if (value.object.get("name")) |n| switch (n) {
        .string => |s| s,
        else => null,
    } else null;
    return .{ .name = name, .workspace_root = value.object.get("workspaces") != null };
}

const Build = struct {
    libraries: []const Library,
    entry_points: []const []const u8,
    targets: []const Target,
};

fn parseBuild(a: Allocator, contents: []const u8) !Build {
    const doc = try kdl.parse(a, contents);
    var libraries: std.ArrayList(Library) = .empty;
    var entry_points: std.ArrayList([]const u8) = .empty;
    var targets: std.ArrayList(Target) = .empty;
    for (doc.nodes) |node| {
        var own_entry_points: std.ArrayList([]const u8) = .empty;
        if (node.findChild("entry_point")) |e| {
            for (e.args) |v| if (v.asString()) |p| try own_entry_points.append(a, p);
        }
        try entry_points.appendSlice(a, own_entry_points.items);
        if (node.args.len == 0) continue;
        const name = node.args[0].asString() orelse continue;
        var srcs: std.ArrayList([]const u8) = .empty;
        var globs: std.ArrayList(Glob) = .empty;
        if (node.findChild("srcs")) |s| {
            for (s.args) |v| if (v.asString()) |p| try srcs.append(a, p);
            for (s.children) |child| {
                if (!std.mem.eql(u8, child.name, "glob")) continue;
                var patterns: std.ArrayList([]const u8) = .empty;
                var excludes: std.ArrayList([]const u8) = .empty;
                for (child.args) |v| if (v.asString()) |p| try patterns.append(a, p);
                for (child.children) |ex| {
                    if (!std.mem.eql(u8, ex.name, "exclude")) continue;
                    for (ex.args) |v| if (v.asString()) |p| try excludes.append(a, p);
                }
                try globs.append(a, .{ .patterns = patterns.items, .excludes = excludes.items });
            }
        }
        if (std.mem.eql(u8, node.name, rule)) {
            try libraries.append(a, .{ .name = name, .srcs = srcs.items, .globs = globs.items });
        } else if (srcs.items.len > 0 or globs.items.len > 0 or own_entry_points.items.len > 0) {
            try targets.append(a, .{ .dir = "", .rule = node.name, .name = name, .srcs = srcs.items, .globs = globs.items, .entry_points = own_entry_points.items });
        }
    }
    return .{ .libraries = libraries.items, .entry_points = entry_points.items, .targets = targets.items };
}

fn candidate(a: Allocator, by_dir: *std.StringHashMapUnmanaged(*Candidate), order: *std.ArrayList(*Candidate), dir: []const u8) !*Candidate {
    if (by_dir.get(dir)) |c| return c;
    const c = try a.create(Candidate);
    c.* = .{ .dir = dir };
    try by_dir.put(a, dir, c);
    try order.append(a, c);
    return c;
}

fn nearest(by_dir: *const std.StringHashMapUnmanaged(*Candidate), path: []const u8) ?*Candidate {
    var dir = dirname(path);
    while (true) {
        if (by_dir.get(dir)) |c| return c;
        if (dir.len == 0) return null;
        dir = dirname(dir);
    }
}

fn isSource(name: []const u8) bool {
    for (source_extensions) |ext| if (std.mem.endsWith(u8, name, ext)) return true;
    return false;
}

fn dirname(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |s| path[0..s] else "";
}

fn basename(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |s| path[s + 1 ..] else path;
}

fn relative(dir: []const u8, path: []const u8) []const u8 {
    return if (dir.len == 0) path else path[dir.len + 1 ..];
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

fn sortedUnique(a: Allocator, items: [][]const u8) ![]const []const u8 {
    std.mem.sort([]const u8, items, {}, lessThan);
    var out: std.ArrayList([]const u8) = .empty;
    for (items) |s| {
        if (out.items.len == 0 or !std.mem.eql(u8, out.items[out.items.len - 1], s)) try out.append(a, s);
    }
    return out.items;
}
