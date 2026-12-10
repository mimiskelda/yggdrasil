const std = @import("std");
const Allocator = std.mem.Allocator;
const kdl = @import("kdl");
const toml = @import("toml.zig");
const sdk = @import("sindri_plugin");
const glob = sdk.glob;

pub const file_globs = [_][]const u8{ "**/Cargo.toml", "**/BUILD.kdl", "**/*.rs", "Cargo.lock", "rustfmt.toml" };

pub const workspace_rule = "cargo_workspace";
pub const workspace_target = "cargo-workspace";
pub const runtime_target = "zig-cc-runtime";
pub const deps_test_target = "cargo-deps-test";
pub const deps_clippy_target = "cargo-deps-clippy";
pub const deps_release_target = "cargo-deps-release";
pub const deps_rule = "rust_deps";
pub const lockfile_rule = "cargo_lockfile";
pub const lockfile_target = "cargo-lock";
pub const provides_prefix = "cargo:";

const library_rule = "rust_library";
const static_library_rule = "rust_static_library";
const binary_rule = "rust_binary";
const test_rule = "rust_test";
const test_target = "test";
const clippy_rule = "rust_clippy";
const clippy_target = "clippy";

const crate_rules = [_][]const u8{ library_rule, static_library_rule, binary_rule };
const test_rules = [_][]const u8{ test_rule, clippy_rule };

const declared_rules = [_]sdk.sync.Rule{
    .{ .rule = workspace_rule, .kind = .required, .name = workspace_target, .when = "the root Cargo workspace (its Cargo.toml, Cargo.lock and rustfmt.toml)" },
    .{ .rule = library_rule, .kind = .required, .when = "every crate with a library, named after the crate" },
    .{ .rule = static_library_rule, .kind = .default, .when = "every crate whose [lib] crate-type is staticlib, named after the crate" },
    .{ .rule = binary_rule, .kind = .default, .when = "every binary of a crate" },
    .{ .rule = test_rule, .kind = .default, .name = test_target, .when = "every crate with a library or a binary" },
    .{ .rule = clippy_rule, .kind = .default, .name = clippy_target, .when = "every crate with a library or a binary" },
    .{ .rule = lockfile_rule, .kind = .default, .name = lockfile_target, .when = "the root Cargo workspace, or each cargo_lockfile target the root BUILD.kdl declares" },
    .{ .rule = deps_rule, .kind = .existing, .when = "each rust_deps target the root BUILD.kdl declares" },
};

pub const declaration: sdk.sync.Declaration = .{ .files = &file_globs, .rules = &declared_rules };
const test_dirs = [_][]const u8{ "tests", "benches", "examples" };
const created_globs = [_][]const u8{ "src/**/*.rs", "tests/**/*.rs", "benches/**/*.rs", "examples/**/*.rs" };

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
    rule: []const u8,
    name: []const u8,
    srcs: []const []const u8,
    globs: []const []const u8,
    files: []const []const u8,
    provides: []const []const u8,
    deps: []const Dep,
};

pub const Error = error{InvalidInput} || Allocator.Error;

const Role = enum { crate, testing };

const Crate = struct {
    dir: []const u8,
    name: []const u8,
    manifest: *toml.Table,
    crate_files: std.ArrayList([]const u8) = .empty,
    test_files: std.ArrayList([]const u8) = .empty,
    deps: std.ArrayList([]const u8) = .empty,
    dev_deps: std.ArrayList([]const u8) = .empty,
    primary: ?[]const u8 = null,
};

pub fn resolve(a: Allocator, files: []const File, skips: sdk.sync.Skips, message: *[]const u8) Error![]const Package {
    var manifests: std.StringHashMapUnmanaged(void) = .empty;
    var builds: std.StringHashMapUnmanaged([]const u8) = .empty;
    var root: ?*toml.Table = null;
    var root_build: ?[]const u8 = null;
    var has_lock = false;
    var has_rustfmt = false;
    for (files) |f| {
        const name = basename(f.path);
        if (std.mem.eql(u8, f.path, "Cargo.lock")) {
            has_lock = true;
        } else if (std.mem.eql(u8, f.path, "rustfmt.toml")) {
            has_rustfmt = true;
        } else if (std.mem.eql(u8, name, "Cargo.toml")) {
            try manifests.put(a, dirname(f.path), {});
            if (f.path.len == name.len) root = try parseManifest(a, f, message);
        } else if (std.mem.eql(u8, name, "BUILD.kdl")) {
            try builds.put(a, dirname(f.path), f.contents);
            if (f.path.len == name.len) root_build = f.contents;
        }
    }
    const workspace = try workspaceOf(a, root) orelse return &.{};

    var crates: std.ArrayList(*Crate) = .empty;
    var by_dir: std.StringHashMapUnmanaged(*Crate) = .empty;
    for (files) |f| {
        const dir = dirname(f.path);
        if (!std.mem.eql(u8, basename(f.path), "Cargo.toml") or dir.len == 0) continue;
        if (!isMember(workspace, dir)) continue;
        const manifest = try parseManifest(a, f, message);
        const package = tableField(manifest, "package") orelse continue;
        const name = stringField(package, "name") orelse
            return fail(a, message, "{s}: [package] has no name", .{f.path});
        const crate = try a.create(Crate);
        crate.* = .{ .dir = dir, .name = name, .manifest = manifest };
        try crate.crate_files.append(a, "Cargo.toml");
        try crates.append(a, crate);
        try by_dir.put(a, dir, crate);
    }

    for (files) |f| {
        if (!std.mem.endsWith(u8, f.path, ".rs")) continue;
        const owner = nearestManifest(&manifests, f.path);
        const crate = by_dir.get(owner) orelse continue;
        const rel = relative(crate.dir, f.path);
        if (std.mem.eql(u8, rel, "build.rs") or std.mem.startsWith(u8, rel, "src/")) {
            try crate.crate_files.append(a, rel);
        } else for (test_dirs) |d| {
            if (std.mem.startsWith(u8, rel, d) and rel.len > d.len and rel[d.len] == '/') try crate.test_files.append(a, rel);
        }
    }

    for (crates.items) |crate| try collectDeps(a, crate, workspace, &by_dir, message);

    const prebuilt = if (root_build) |source| try targetsOf(a, "BUILD.kdl", source, &.{deps_rule}, message) else &.{};

    var out: std.ArrayList(Package) = .empty;
    var workspace_srcs: std.ArrayList([]const u8) = .empty;
    try workspace_srcs.append(a, "Cargo.toml");
    if (has_lock) try workspace_srcs.append(a, "Cargo.lock");
    if (has_rustfmt) try workspace_srcs.append(a, "rustfmt.toml");
    try out.append(a, .{
        .dir = "",
        .rule = workspace_rule,
        .name = workspace_target,
        .srcs = workspace_srcs.items,
        .globs = &.{},
        .files = workspace_srcs.items,
        .provides = &.{},
        .deps = &.{},
    });
    for (crates.items) |crate| try crateTargets(a, &out, crate, builds.get(crate.dir), prebuilt, message);

    var lock_srcs: std.ArrayList([]const u8) = .empty;
    var lock_globs: std.ArrayList([]const u8) = .empty;
    var lock_files: std.ArrayList([]const u8) = .empty;
    for (crates.items) |crate| {
        for (crate.crate_files.items) |f| try lock_files.append(a, try std.mem.concat(a, u8, &.{ crate.dir, "/", f }));
        const shape = try Shape.init(a, crate.dir, crate.crate_files.items, &.{});
        for (shape.srcs) |f| try lock_srcs.append(a, try std.mem.concat(a, u8, &.{ crate.dir, "/", f }));
        for (shape.globs) |g| try lock_globs.append(a, try std.mem.concat(a, u8, &.{ crate.dir, "/", g }));
    }
    const lock_deps = try a.dupe(Dep, &.{.{ .target = .{ .dir = "", .name = workspace_target } }});
    var lock_names: std.ArrayList([]const u8) = .empty;
    if (root_build) |source| {
        for (try targetsOf(a, "BUILD.kdl", source, &.{lockfile_rule}, message)) |t| try lock_names.append(a, t.name);
    }
    if (lock_names.items.len == 0) try lock_names.append(a, lockfile_target);
    for (lock_names.items) |name| try out.append(a, .{
        .dir = "",
        .rule = lockfile_rule,
        .name = name,
        .srcs = lock_srcs.items,
        .globs = lock_globs.items,
        .files = try sortedUnique(a, lock_files.items),
        .provides = &.{},
        .deps = lock_deps,
    });

    if (prebuilt.len > 0) {
        var manifest_files: std.ArrayList([]const u8) = .empty;
        for (crates.items) |crate| try manifest_files.append(a, try std.mem.concat(a, u8, &.{ crate.dir, "/Cargo.toml" }));
        const prebuilt_srcs = try sortedUnique(a, manifest_files.items);
        const prebuilt_deps = try a.dupe(Dep, &.{ .{ .target = .{ .dir = "", .name = workspace_target } }, .{ .target = .{ .dir = "", .name = runtime_target } } });
        for (prebuilt) |t| try out.append(a, .{
            .dir = "",
            .rule = deps_rule,
            .name = t.name,
            .srcs = prebuilt_srcs,
            .globs = &.{},
            .files = prebuilt_srcs,
            .provides = &.{},
            .deps = prebuilt_deps,
        });
    }

    std.mem.sort(Package, out.items, {}, struct {
        fn lt(_: void, x: Package, y: Package) bool {
            return std.mem.lessThan(u8, x.dir, y.dir);
        }
    }.lt);
    return withoutSkipped(a, out.items, skips);
}

fn withoutSkipped(a: Allocator, packages: []const Package, skips: sdk.sync.Skips) Allocator.Error![]const Package {
    var skipped: std.StringHashMapUnmanaged(void) = .empty;
    for (packages) |p| {
        if (skips.has(p.rule, p.dir)) try skipped.put(a, try label(a, p.dir, p.name), {});
    }
    if (skipped.count() == 0) return packages;
    var kept: std.ArrayList(Package) = .empty;
    for (packages) |p| {
        if (skipped.contains(try label(a, p.dir, p.name))) continue;
        var deps: std.ArrayList(Dep) = .empty;
        for (p.deps) |d| switch (d) {
            .target => |t| if (!skipped.contains(try label(a, t.dir, t.name))) try deps.append(a, d),
            .import => try deps.append(a, d),
        };
        var copy = p;
        copy.deps = deps.items;
        try kept.append(a, copy);
    }
    return kept.items;
}

fn label(a: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(a, u8, &.{ dir, ":", name });
}

const Workspace = struct {
    members: []const []const u8,
    exclude: []const []const u8,
    dependencies: ?*toml.Table,
};

fn workspaceOf(a: Allocator, root: ?*toml.Table) Allocator.Error!?Workspace {
    const ws = tableField(root orelse return null, "workspace") orelse return null;
    return .{
        .members = try stringArray(a, ws, "members"),
        .exclude = try stringArray(a, ws, "exclude"),
        .dependencies = tableField(ws, "dependencies"),
    };
}

fn isMember(ws: Workspace, dir: []const u8) bool {
    for (ws.exclude) |e| {
        const ex = std.mem.trimEnd(u8, e, "/");
        if (std.mem.eql(u8, ex, dir) or (std.mem.startsWith(u8, dir, ex) and dir.len > ex.len and dir[ex.len] == '/')) return false;
    }
    for (ws.members) |m| if (glob.match(std.mem.trimEnd(u8, m, "/"), dir)) return true;
    return false;
}

fn collectDeps(a: Allocator, crate: *Crate, ws: Workspace, by_dir: *const std.StringHashMapUnmanaged(*Crate), message: *[]const u8) Error!void {
    var scopes: std.ArrayList(*toml.Table) = .empty;
    try scopes.append(a, crate.manifest);
    if (tableField(crate.manifest, "target")) |targets| {
        for (targets.values.items) |v| if (v == .table) try scopes.append(a, v.table);
    }
    for (scopes.items) |scope| {
        inline for (.{ .{ "dependencies", false }, .{ "build-dependencies", false }, .{ "dev-dependencies", true } }) |kind| {
            if (tableField(scope, kind[0])) |table| {
                for (table.keys.items, table.values.items) |key, value| {
                    const name = try pathDep(a, crate, ws, by_dir, key, value, message) orelse continue;
                    if (std.mem.eql(u8, name, crate.name)) continue;
                    try (if (kind[1]) &crate.dev_deps else &crate.deps).append(a, name);
                }
            }
        }
    }
}

fn pathDep(a: Allocator, crate: *const Crate, ws: Workspace, by_dir: *const std.StringHashMapUnmanaged(*Crate), key: []const u8, value: toml.Value, message: *[]const u8) Error!?[]const u8 {
    if (value != .table) return null;
    var spec = value.table;
    var base = crate.dir;
    if (boolField(spec, "workspace") == true) {
        const deps = ws.dependencies orelse
            return fail(a, message, "{s}/Cargo.toml: {s}.workspace = true, but the root Cargo.toml has no [workspace.dependencies]", .{ crate.dir, key });
        const inherited = deps.get(key) orelse
            return fail(a, message, "{s}/Cargo.toml: {s}.workspace = true, but [workspace.dependencies] has no {s}", .{ crate.dir, key, key });
        if (inherited != .table) return null;
        spec = inherited.table;
        base = "";
    }
    const path = stringField(spec, "path") orelse return null;
    const dir = joinPath(a, base, path) catch return null;
    const target = by_dir.get(dir) orelse return null;
    return target.name;
}

fn crateTargets(a: Allocator, out: *std.ArrayList(Package), crate: *Crate, build: ?[]const u8, prebuilt: []const Declared, message: *[]const u8) Error!void {
    std.mem.sort([]const u8, crate.crate_files.items, {}, lessThan);
    std.mem.sort([]const u8, crate.test_files.items, {}, lessThan);
    const crate_files = crate.crate_files.items;
    const all_files = try sortedUnique(a, try std.mem.concat(a, []const u8, &.{ crate_files, crate.test_files.items }));

    var crate_shape = try Shape.init(a, crate.dir, crate_files, crate.deps.items);
    var test_shape = try Shape.init(a, crate.dir, all_files, try std.mem.concat(a, []const u8, &.{ crate.deps.items, crate.dev_deps.items }));
    crate_shape.prebuilt = prebuilt;
    test_shape.prebuilt = prebuilt;

    const start = out.items.len;
    const provides = try a.dupe([]const u8, &.{try std.mem.concat(a, u8, &.{ provides_prefix, crate.name })});
    const lib = try libraryRule(a, crate);
    if (lib) |rule| {
        try out.append(a, try crate_shape.target(a, rule, crate.name, provides));
        crate.primary = crate.name;
    }
    for (try binaries(a, crate)) |bin| {
        const name = if (lib != null and std.mem.eql(u8, bin, crate.name)) try std.mem.concat(a, u8, &.{ bin, "-bin" }) else bin;
        const owns_key = lib == null and std.mem.eql(u8, bin, crate.name);
        try out.append(a, try crate_shape.target(a, binary_rule, name, if (owns_key) provides else &.{}));
        if (crate.primary == null or owns_key) crate.primary = name;
    }
    if (crate.primary == null) return;
    try out.append(a, try test_shape.target(a, test_rule, test_target, &.{}));
    try out.append(a, try test_shape.target(a, clippy_rule, clippy_target, &.{}));

    if (build) |source| {
        const path = try std.mem.concat(a, u8, &.{ crate.dir, "/BUILD.kdl" });
        next: for (try targetsOf(a, path, source, &(crate_rules ++ test_rules), message)) |t| {
            for (out.items[start..]) |p| if (std.mem.eql(u8, p.name, t.name)) continue :next;
            const shape = if (isOneOf(t.rule, &test_rules)) test_shape else crate_shape;
            try out.append(a, try shape.target(a, t.rule, t.name, &.{}));
        }
    }

    for (out.items[start..], start..) |p, i| {
        for (out.items[start..i]) |q| if (std.mem.eql(u8, p.name, q.name))
            return fail(a, message, "{s}/Cargo.toml: two targets named \"{s}\" (rename the binary)", .{ crate.dir, p.name });
    }
}

const Shape = struct {
    dir: []const u8,
    srcs: []const []const u8,
    globs: []const []const u8,
    files: []const []const u8,
    dep_names: [][]const u8,
    prebuilt: []const Declared = &.{},

    fn init(a: Allocator, dir: []const u8, files: []const []const u8, dep_names: [][]const u8) Allocator.Error!Shape {
        var srcs: std.ArrayList([]const u8) = .empty;
        var globs: std.ArrayList([]const u8) = .empty;
        next: for (files) |f| {
            for (created_globs) |g| if (glob.match(g, f)) {
                if (!isOneOf(g, globs.items)) try globs.append(a, g);
                continue :next;
            };
            try srcs.append(a, f);
        }
        return .{ .dir = dir, .srcs = srcs.items, .globs = globs.items, .files = files, .dep_names = dep_names };
    }

    fn target(self: Shape, a: Allocator, rule: []const u8, name: []const u8, provides: []const []const u8) Allocator.Error!Package {
        return .{
            .dir = self.dir,
            .rule = rule,
            .name = name,
            .srcs = self.srcs,
            .globs = self.globs,
            .files = self.files,
            .provides = provides,
            .deps = try depsOf(a, prebuiltDeps(rule, self.prebuilt), self.dep_names),
        };
    }
};

fn libraryRule(a: Allocator, crate: *const Crate) Allocator.Error!?[]const u8 {
    const lib = tableField(crate.manifest, "lib");
    if (lib) |l| {
        for (try stringArray(a, l, "crate-type")) |t| if (std.mem.eql(u8, t, "staticlib")) return static_library_rule;
        return library_rule;
    }
    if (boolField(tableField(crate.manifest, "package").?, "autolib") == false) return null;
    for (crate.crate_files.items) |f| if (std.mem.eql(u8, f, "src/lib.rs")) return library_rule;
    return null;
}

fn binaries(a: Allocator, crate: *const Crate) Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    if (crate.manifest.get("bin")) |bins| if (bins == .array) {
        for (bins.array) |b| if (b == .table) {
            if (stringField(b.table, "name")) |n| try names.append(a, n);
        };
    };
    if (boolField(tableField(crate.manifest, "package").?, "autobins") != false) {
        for (crate.crate_files.items) |f| {
            if (std.mem.eql(u8, f, "src/main.rs")) {
                try names.append(a, crate.name);
            } else if (std.mem.startsWith(u8, f, "src/bin/")) {
                const rest = f["src/bin/".len..];
                if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
                    if (std.mem.eql(u8, rest[slash..], "/main.rs")) try names.append(a, rest[0..slash]);
                } else try names.append(a, rest[0 .. rest.len - ".rs".len]);
            }
        }
    }
    return sortedUnique(a, names.items);
}

fn prebuiltDeps(rule: []const u8, declared: []const Declared) ?[]const u8 {
    const name = if (std.mem.eql(u8, rule, test_rule))
        deps_test_target
    else if (std.mem.eql(u8, rule, clippy_rule))
        deps_clippy_target
    else if (std.mem.eql(u8, rule, binary_rule) or std.mem.eql(u8, rule, static_library_rule))
        deps_release_target
    else
        return null;
    for (declared) |d| if (std.mem.eql(u8, d.name, name)) return name;
    return null;
}

fn depsOf(a: Allocator, prebuilt: ?[]const u8, names: [][]const u8) Allocator.Error![]const Dep {
    var deps: std.ArrayList(Dep) = .empty;
    if (prebuilt) |name| try deps.append(a, .{ .target = .{ .dir = "", .name = name } });
    try deps.append(a, .{ .target = .{ .dir = "", .name = workspace_target } });
    try deps.append(a, .{ .target = .{ .dir = "", .name = runtime_target } });
    for (try sortedUnique(a, names)) |n| try deps.append(a, .{ .import = try std.mem.concat(a, u8, &.{ provides_prefix, n }) });
    return deps.items;
}

const Declared = struct { rule: []const u8, name: []const u8 };

fn targetsOf(a: Allocator, path: []const u8, source: []const u8, rules: []const []const u8, message: *[]const u8) Error![]const Declared {
    const doc = kdl.parse(a, source) catch return fail(a, message, "{s}: not valid KDL", .{path});
    var found: std.ArrayList(Declared) = .empty;
    for (doc.nodes) |node| {
        if (!isOneOf(node.name, rules) or node.args.len == 0) continue;
        if (node.args[0].asString()) |n| try found.append(a, .{ .rule = node.name, .name = n });
    }
    return found.items;
}

fn parseManifest(a: Allocator, f: File, message: *[]const u8) Error!*toml.Table {
    return toml.parse(a, f.contents) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidToml => fail(a, message, "{s}: not valid TOML", .{f.path}),
    };
}

fn fail(a: Allocator, message: *[]const u8, comptime fmt: []const u8, args: anytype) Error {
    message.* = try std.fmt.allocPrint(a, fmt, args);
    return error.InvalidInput;
}

fn tableField(t: *const toml.Table, key: []const u8) ?*toml.Table {
    const v = t.get(key) orelse return null;
    return if (v == .table) v.table else null;
}

fn stringField(t: *const toml.Table, key: []const u8) ?[]const u8 {
    const v = t.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn boolField(t: *const toml.Table, key: []const u8) ?bool {
    const v = t.get(key) orelse return null;
    return if (v == .boolean) v.boolean else null;
}

fn stringArray(a: Allocator, t: *const toml.Table, key: []const u8) Allocator.Error![]const []const u8 {
    const v = t.get(key) orelse return &.{};
    if (v != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array) |e| if (e == .string) try out.append(a, e.string);
    return out.items;
}

fn nearestManifest(manifests: *const std.StringHashMapUnmanaged(void), path: []const u8) []const u8 {
    var dir = dirname(path);
    while (dir.len > 0) : (dir = dirname(dir)) {
        if (manifests.contains(dir)) return dir;
    }
    return "";
}

fn joinPath(a: Allocator, dir: []const u8, rel: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, dir, '/');
    while (it.next()) |p| if (p.len > 0) try parts.append(a, p);
    it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..")) {
            if (parts.pop() == null) return error.OutsideWorkspace;
        } else try parts.append(a, p);
    }
    return std.mem.join(a, "/", parts.items);
}

fn isOneOf(s: []const u8, set: []const []const u8) bool {
    for (set) |x| if (std.mem.eql(u8, s, x)) return true;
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

fn sortedUnique(a: Allocator, items: [][]const u8) Allocator.Error![]const []const u8 {
    std.mem.sort([]const u8, items, {}, lessThan);
    var out: std.ArrayList([]const u8) = .empty;
    for (items) |s| {
        if (out.items.len == 0 or !std.mem.eql(u8, out.items[out.items.len - 1], s)) try out.append(a, s);
    }
    return out.items;
}
