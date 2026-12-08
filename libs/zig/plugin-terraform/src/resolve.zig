const std = @import("std");
const Allocator = std.mem.Allocator;
const kdl = @import("kdl");
const hcl = @import("hcl.zig");

pub const rule = "terraform_module";
pub const root_name = "root";

pub const lock_name = ".terraform.lock.hcl";

pub const file_globs = [_][]const u8{ "**/BUILD.kdl", "**/" ++ lock_name, "**/*.tf", "**/*.tofu", "**/*.tf.json", "**/*.tofu.json" };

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

pub const When = enum { every, validate, root };

pub const Companion = struct { rule: []const u8, name: []const u8, when: When };

pub const companions = [_]Companion{
    .{ .rule = "terraform_fmt_check", .name = "fmt-check", .when = .every },
    .{ .rule = "terraform_fmt", .name = "fmt", .when = .every },
    .{ .rule = "terraform_validate", .name = "validate", .when = .validate },
    .{ .rule = "terraform_plan", .name = "plan", .when = .root },
    .{ .rule = "terraform_apply", .name = "apply", .when = .root },
};

const set_up_rules = [_][]const u8{ "terraform_fmt_check", "terraform_fmt", "terraform_validate", "terraform_plan", "terraform_apply", "terraform_destroy" };

const Target = struct { rule: []const u8, name: []const u8 };

const State = enum { unknown, visiting, yes, no };

const Closure = enum { offline, local };

const Module = struct {
    dir: []const u8,
    name: []const u8 = "",
    sources: std.ArrayList(File) = .empty,
    targets: []const Target = &.{},
    calls: []const []const u8 = &.{},
    needs_providers: bool = false,
    non_local_call: bool = false,
    offline: State = .unknown,
    local: State = .unknown,
};

pub fn resolve(a: Allocator, files: []const File, stores: []const Store, message: *[]const u8) Error![]const Package {
    var by_dir: std.StringArrayHashMapUnmanaged(*Module) = .empty;
    var builds: std.StringHashMapUnmanaged(File) = .empty;
    var locks: std.StringHashMapUnmanaged(void) = .empty;
    for (files) |f| {
        const dir = dirname(f.path);
        if (std.mem.eql(u8, basename(f.path), "BUILD.kdl")) {
            try builds.put(a, dir, f);
        } else if (std.mem.eql(u8, basename(f.path), lock_name)) {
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
        m.targets = try targetsOf(a, builds.get(m.dir), message);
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
                const dir = (if (call.source) |s| try localModule(a, m.dir, s) else null) orelse {
                    m.non_local_call = true;
                    continue;
                };
                if (std.mem.eql(u8, dir, m.dir) or !by_dir.contains(dir)) {
                    m.non_local_call = true;
                    continue;
                }
                try deps.append(a, dir);
                try called.put(a, dir, {});
            }
        }
        if (locks.contains(m.dir)) try names.append(a, lock_name);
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
        const is_offline = closed(&by_dir, m, .offline);
        const store = if (!is_offline and closed(&by_dir, m, .local)) try storeFor(a, stores, m.dir) else null;
        const validate_attrs: []const Attr = if (store) |name| try a.dupe(Attr, &.{.{ .key = "providers", .value = name }}) else &.{};
        for (companions) |c| {
            const name = existing(m.targets, c.rule, c.name) orelse name: {
                const wanted = switch (c.when) {
                    .every => true,
                    .validate => is_offline or store != null,
                    .root => !set_up and !called.contains(m.dir),
                };
                if (!wanted or taken.contains(c.name)) continue;
                try taken.put(a, c.name, {});
                break :name c.name;
            };
            const attrs: []const Attr = if (c.when == .validate) validate_attrs else &.{};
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

fn closed(by_dir: *const std.StringArrayHashMapUnmanaged(*Module), m: *Module, comptime which: Closure) bool {
    const state = &@field(m, @tagName(which));
    switch (state.*) {
        .yes => return true,
        .no, .visiting => return false,
        .unknown => {},
    }
    state.* = .visiting;
    var ok = !m.non_local_call and (which == .local or !m.needs_providers);
    if (ok) for (m.calls) |dir| {
        if (!closed(by_dir, by_dir.get(dir).?, which)) {
            ok = false;
            break;
        }
    };
    state.* = if (ok) .yes else .no;
    return ok;
}

fn storeFor(a: Allocator, stores: []const Store, dir: []const u8) Allocator.Error!?[]const u8 {
    const lockfile = if (dir.len == 0) lock_name else try std.mem.concat(a, u8, &.{ dir, "/", lock_name });
    for (stores) |st| if (std.mem.eql(u8, st.lockfile, lockfile)) return st.name;
    return null;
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

fn targetsOf(a: Allocator, build: ?File, message: *[]const u8) Error![]const Target {
    const f = build orelse return &.{};
    const doc = kdl.parse(a, f.contents) catch return fail(a, message, "{s}: not valid KDL", .{f.path});
    var out: std.ArrayList(Target) = .empty;
    for (doc.nodes) |node| {
        if (node.args.len != 1) continue;
        const name = node.args[0].asString() orelse continue;
        try out.append(a, .{ .rule = node.name, .name = name });
    }
    return out.items;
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
