const std = @import("std");
const Allocator = std.mem.Allocator;
const kdl = @import("kdl");
const sync = @import("sindri_plugin").sync;
const hcl = @import("hcl.zig");

pub const rule = "terraform_module";
pub const root_name = "root";

pub const lock_name = ".terraform.lock.hcl";

pub const vendor_rule = "terraform_modules_vendor";
pub const default_vendor_dir = "terraform_modules";
pub const manifest_name = "modules.json";

pub const file_globs = [_][]const u8{ "**/BUILD.kdl", "**/" ++ lock_name, "**/" ++ manifest_name, "**/*.tf", "**/*.tofu", "**/*.tf.json", "**/*.tofu.json" };

const extensions = [_][]const u8{ ".tf", ".tofu", ".tf.json", ".tofu.json" };

pub const File = struct {
    path: []const u8,
    contents: []const u8,
};

pub const Dep = union(enum) {
    import: []const u8,
    target: struct { dir: []const u8, name: []const u8 },
};

pub const Store = struct {
    name: []const u8,
    lockfile: []const u8,
};

pub const Attr = struct {
    key: []const u8,
    value: []const u8,
};

pub const Package = struct {
    dir: []const u8,
    rule: []const u8 = rule,
    name: []const u8,
    srcs: []const []const u8 = &.{},
    globs: []const []const u8 = &.{},
    files: ?[]const []const u8 = null,
    provides: []const []const u8 = &.{},
    deps: []const Dep,
    attrs: []const Attr = &.{},
};

pub const Error = error{InvalidInput} || Allocator.Error;

pub const When = enum { every, validate, root, vendor };

pub const Companion = struct { rule: []const u8, name: []const u8, when: When, about: []const u8 };

const every_module = "every directory with Terraform files";
const root_not_set_up = "a root module (one no other module calls) whose BUILD.kdl has no Terraform command target yet";

pub const companions = [_]Companion{
    .{ .rule = "terraform_fmt_check", .name = "fmt-check", .when = .every, .about = every_module },
    .{ .rule = "terraform_fmt", .name = "fmt", .when = .every, .about = every_module },
    .{ .rule = "terraform_validate", .name = "validate", .when = .validate, .about = "a module whose local module calls all resolve, whose providers are pinned by a store and whose remote modules are vendored" },
    .{ .rule = "terraform_plan", .name = "plan", .when = .root, .about = root_not_set_up },
    .{ .rule = "terraform_apply", .name = "apply", .when = .root, .about = root_not_set_up },
    .{ .rule = vendor_rule, .name = "modules-vendor", .when = .vendor, .about = "a root module that calls a remote module, itself or through its local modules" },
};

pub const declaration: sync.Declaration = .{ .files = &file_globs, .rules = &declared_rules };

const declared_rules = rules: {
    var out: [companions.len + 1]sync.Rule = undefined;
    out[0] = .{ .rule = rule, .kind = .required, .when = every_module };
    for (companions, out[1..]) |c, *r| r.* = .{ .rule = c.rule, .kind = .default, .name = c.name, .when = c.about };
    break :rules out;
};

const set_up_rules = [_][]const u8{ "terraform_fmt_check", "terraform_fmt", "terraform_validate", "terraform_plan", "terraform_apply", "terraform_destroy" };

const Target = struct { rule: []const u8, name: []const u8 };

const State = enum { unknown, visiting, yes, no };

const Closure = enum { local, providers, remote };

const Build = struct {
    targets: []const Target = &.{},
    vendor: []const u8 = default_vendor_dir,
};

const Module = struct {
    dir: []const u8,
    name: []const u8 = "",
    sources: std.ArrayList(File) = .empty,
    targets: []const Target = &.{},
    vendor: []const u8 = default_vendor_dir,
    calls: []const []const u8 = &.{},
    needs_providers: bool = false,
    remote_call: bool = false,
    blocked: bool = false,
    local: State = .unknown,
    providers: State = .unknown,
    remote: State = .unknown,
};

pub fn resolve(a: Allocator, files: []const File, stores: []const Store, skips: sync.Skips, message: *[]const u8) Error![]const Package {
    var builds: std.StringHashMapUnmanaged(File) = .empty;
    var dirs: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (files) |f| {
        const dir = dirname(f.path);
        if (std.mem.eql(u8, basename(f.path), "BUILD.kdl")) {
            try builds.put(a, dir, f);
        } else if (extensionOf(f.path) != null) {
            try dirs.put(a, dir, {});
        }
    }

    const order = try a.dupe([]const u8, dirs.keys());
    std.mem.sort([]const u8, order, {}, shallower);
    var vendor_dirs: std.StringHashMapUnmanaged([]const u8) = .empty;
    var parsed: std.StringHashMapUnmanaged(Build) = .empty;
    for (order) |dir| {
        if (vendorOwner(&vendor_dirs, dir) != null) continue;
        const build = try readBuild(a, builds.get(dir), message);
        try parsed.put(a, dir, build);
        try vendor_dirs.put(a, try join(a, dir, build.vendor), dir);
    }

    var by_dir: std.StringArrayHashMapUnmanaged(*Module) = .empty;
    var locks: std.StringHashMapUnmanaged(void) = .empty;
    var vendored: std.StringHashMapUnmanaged(void) = .empty;
    for (files) |f| {
        const dir = dirname(f.path);
        if (vendorOwner(&vendor_dirs, dir) != null) {
            if (std.mem.eql(u8, basename(f.path), manifest_name)) if (vendor_dirs.get(dir)) |owner| try vendored.put(a, owner, {});
            continue;
        }
        if (std.mem.eql(u8, basename(f.path), lock_name)) {
            try locks.put(a, dir, {});
        } else if (extensionOf(f.path) != null) {
            const entry = try by_dir.getOrPut(a, dir);
            if (!entry.found_existing) {
                entry.value_ptr.* = try a.create(Module);
                entry.value_ptr.*.* = .{ .dir = dir };
            }
            try entry.value_ptr.*.sources.append(a, f);
        }
    }

    for (by_dir.values()) |m| {
        const build = parsed.get(m.dir).?;
        m.targets = build.targets;
        m.vendor = build.vendor;
        m.name = existing(m.targets, rule, if (m.dir.len == 0) root_name else basename(m.dir)) orelse
            if (m.dir.len == 0) root_name else basename(m.dir);
    }

    var called: std.StringHashMapUnmanaged(void) = .empty;
    var out: std.ArrayList(Package) = .empty;
    var globs_of: std.ArrayList([]const []const u8) = .empty;
    var files_of: std.ArrayList([]const []const u8) = .empty;
    for (by_dir.values()) |m| {
        var names: std.ArrayList([]const u8) = .empty;
        var globs: std.ArrayList([]const u8) = .empty;
        var deps: std.ArrayList([]const u8) = .empty;
        for (m.sources.items) |f| {
            const name = basename(f.path);
            try names.append(a, name);
            try globs.append(a, try std.mem.concat(a, u8, &.{ "*", extensionOf(name).? }));
            const found = if (std.mem.endsWith(u8, name, ".json"))
                hcl.jsonScan(a, f.contents) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidJson => return fail(a, message, "{s}: not valid JSON", .{f.path}),
                }
            else
                try hcl.scan(a, f.contents);
            if (found.providers.len > 0) m.needs_providers = true;
            for (found.modules) |call| {
                const source = call.source orelse {
                    m.blocked = true;
                    continue;
                };
                if (!isLocalPath(source)) {
                    m.remote_call = true;
                    continue;
                }
                const dir = try localModule(a, m.dir, source) orelse {
                    m.blocked = true;
                    continue;
                };
                if (std.mem.eql(u8, dir, m.dir) or !by_dir.contains(dir)) {
                    m.blocked = true;
                    continue;
                }
                try deps.append(a, dir);
                try called.put(a, dir, {});
            }
        }
        if (locks.contains(m.dir)) try names.append(a, lock_name);
        if (vendored.contains(m.dir)) {
            try globs.append(a, try std.mem.concat(a, u8, &.{ m.vendor, "/**" }));
            try names.append(a, try std.mem.concat(a, u8, &.{ m.vendor, "/", manifest_name }));
        }
        m.calls = try sortedUnique(a, deps.items);
        try globs_of.append(a, try sortedUnique(a, globs.items));
        try files_of.append(a, try sortedUnique(a, names.items));
    }

    for (by_dir.values(), globs_of.items, files_of.items) |m, globs, names| {
        var targets: std.ArrayList(Dep) = .empty;
        for (m.calls) |dir| try targets.append(a, .{ .target = .{ .dir = dir, .name = by_dir.get(dir).?.name } });
        const srcs: []const []const u8 = if (locks.contains(m.dir)) &.{lock_name} else &.{};
        try out.append(a, .{ .dir = m.dir, .name = m.name, .srcs = srcs, .globs = globs, .files = names, .deps = targets.items });

        var taken: std.StringHashMapUnmanaged(void) = .empty;
        for (m.targets) |t| try taken.put(a, t.name, {});
        try taken.put(a, m.name, {});
        const set_up = for (m.targets) |t| {
            if (contains(&set_up_rules, t.rule)) break true;
        } else false;
        const module_dep = try a.dupe(Dep, &.{.{ .target = .{ .dir = m.dir, .name = m.name } }});
        const local = closure(&by_dir, m, .local);
        const providers = local and closure(&by_dir, m, .providers);
        const remote = local and closure(&by_dir, m, .remote);
        const store = if (providers or remote) try storeFor(a, stores, m.dir) else null;
        var validate_attrs: std.ArrayList(Attr) = .empty;
        if (store) |name| try validate_attrs.append(a, .{ .key = "providers", .value = name });
        if (remote) try validate_attrs.append(a, .{ .key = "modules", .value = m.vendor });
        for (companions) |c| {
            if (skips.has(c.rule, m.dir)) continue;
            const name = existing(m.targets, c.rule, c.name) orelse name: {
                const wanted = switch (c.when) {
                    .every => true,
                    .validate => local and (!providers or store != null) and (!remote or vendored.contains(m.dir)),
                    .root => !set_up and !called.contains(m.dir),
                    .vendor => remote and !called.contains(m.dir),
                };
                if (!wanted or taken.contains(c.name)) continue;
                try taken.put(a, c.name, {});
                break :name c.name;
            };
            const attrs: []const Attr = if (c.when == .validate) validate_attrs.items else &.{};
            try out.append(a, .{ .dir = m.dir, .rule = c.rule, .name = name, .deps = module_dep, .attrs = attrs });
        }
    }
    std.mem.sort(Package, out.items, {}, struct {
        fn lt(_: void, x: Package, y: Package) bool {
            return std.mem.lessThan(u8, x.dir, y.dir);
        }
    }.lt);
    return out.items;
}

fn closure(by_dir: *const std.StringArrayHashMapUnmanaged(*Module), m: *Module, comptime which: Closure) bool {
    const state = &@field(m, @tagName(which));
    switch (state.*) {
        .yes => return true,
        .no, .visiting => return false,
        .unknown => {},
    }
    state.* = .visiting;
    const every = which == .local;
    var result = switch (which) {
        .local => !m.blocked,
        .providers => m.needs_providers,
        .remote => m.remote_call,
    };
    if (result == every) for (m.calls) |dir| {
        if (closure(by_dir, by_dir.get(dir).?, which) != every) {
            result = !every;
            break;
        }
    };
    state.* = if (result) .yes else .no;
    return result;
}

fn storeFor(a: Allocator, stores: []const Store, dir: []const u8) Allocator.Error!?[]const u8 {
    const lockfile = if (dir.len == 0) lock_name else try std.mem.concat(a, u8, &.{ dir, "/", lock_name });
    for (stores) |st| if (std.mem.eql(u8, st.lockfile, lockfile)) return st.name;
    return null;
}

fn isLocalPath(source: []const u8) bool {
    return std.mem.startsWith(u8, source, "./") or std.mem.startsWith(u8, source, "../");
}

pub fn localModule(a: Allocator, dir: []const u8, source: []const u8) Allocator.Error!?[]const u8 {
    if (!isLocalPath(source)) return null;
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

fn readBuild(a: Allocator, build: ?File, message: *[]const u8) Error!Build {
    const f = build orelse return .{};
    const doc = kdl.parse(a, f.contents) catch return fail(a, message, "{s}: not valid KDL", .{f.path});
    var out: std.ArrayList(Target) = .empty;
    var vendor: ?[]const u8 = null;
    for (doc.nodes) |node| {
        if (vendor == null and std.mem.eql(u8, node.name, vendor_rule)) {
            vendor = default_vendor_dir;
            if (node.findChild("dir")) |child| if (child.args.len > 0) if (child.args[0].asString()) |dir| {
                if (!isVendorDir(dir)) return fail(a, message, "{s}: {s} dir \"{s}\" must be a relative path inside the module: letters, digits, '.', '_', '-' and '/', with no empty components, none starting with '.' and none named node_modules or sindri-out, which Sindri skips", .{ f.path, vendor_rule, dir });
                vendor = dir;
            };
        }
        if (node.args.len != 1) continue;
        const name = node.args[0].asString() orelse continue;
        try out.append(a, .{ .rule = node.name, .name = name });
    }
    return .{ .targets = out.items, .vendor = vendor orelse default_vendor_dir };
}

fn isVendorDir(path: []const u8) bool {
    for (path) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._-/", c) == null) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |p| {
        if (p.len == 0 or p[0] == '.' or std.mem.eql(u8, p, "node_modules") or std.mem.eql(u8, p, "sindri-out")) return false;
    }
    return true;
}

fn vendorOwner(vendor_dirs: *const std.StringHashMapUnmanaged([]const u8), dir: []const u8) ?[]const u8 {
    var rest = dir;
    while (true) {
        if (vendor_dirs.get(rest)) |owner| return owner;
        rest = rest[0 .. std.mem.lastIndexOfScalar(u8, rest, '/') orelse return null];
    }
}

fn join(a: Allocator, dir: []const u8, path: []const u8) Allocator.Error![]const u8 {
    return if (dir.len == 0) path else std.mem.concat(a, u8, &.{ dir, "/", path });
}

fn depth(dir: []const u8) usize {
    return if (dir.len == 0) 0 else std.mem.count(u8, dir, "/") + 1;
}

fn shallower(_: void, x: []const u8, y: []const u8) bool {
    return depth(x) < depth(y);
}

fn existing(targets: []const Target, kind: []const u8, default: []const u8) ?[]const u8 {
    var first: ?[]const u8 = null;
    for (targets) |t| {
        if (!std.mem.eql(u8, t.rule, kind)) continue;
        if (std.mem.eql(u8, t.name, default)) return t.name;
        if (first == null) first = t.name;
    }
    return first;
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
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
