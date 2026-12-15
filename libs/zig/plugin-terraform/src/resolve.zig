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

pub const tests_dir = "tests";

pub const file_globs = [_][]const u8{ "**/BUILD.kdl", "**/" ++ lock_name, "**/" ++ manifest_name, "**/*.tf", "**/*.tofu", "**/*.tf.json", "**/*.tofu.json", "**/*" ++ test_extensions[0], "**/*" ++ test_extensions[1] };

const extensions = [_][]const u8{ ".tf", ".tofu", ".tf.json", ".tofu.json" };

const test_extensions = [_][]const u8{ ".tftest.hcl", ".tftest.json" };

const formatted_extensions = [_][]const u8{ ".tf", ".tofu", ".tftest.hcl" };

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

pub const When = enum { every, validate, tests, root, vendor };

pub const TestSrcs = enum { none, formatted, all };

pub const Companion = struct { rule: []const u8, name: []const u8, when: When, about: []const u8, test_srcs: TestSrcs = .none };

const every_module = "every directory with Terraform files";
const root_module = "a root module: one no other module in scope calls";

pub const companions = [_]Companion{
    .{ .rule = "terraform_fmt_check", .name = "fmt-check", .when = .every, .about = every_module, .test_srcs = .formatted },
    .{ .rule = "terraform_fmt", .name = "fmt", .when = .every, .about = every_module },
    .{ .rule = "terraform_validate", .name = "validate", .when = .validate, .about = "a module whose local module calls all resolve, whose providers are pinned by its own lock file and whose remote modules are vendored" },
    .{ .rule = "terraform_test", .name = "test", .when = .tests, .about = "a module with a test file in its tests directory for which terraform_validate is created", .test_srcs = .all },
    .{ .rule = "terraform_plan", .name = "plan", .when = .root, .about = root_module },
    .{ .rule = "terraform_apply", .name = "apply", .when = .root, .about = root_module },
    .{ .rule = "terraform_destroy", .name = "destroy", .when = .root, .about = root_module },
    .{ .rule = vendor_rule, .name = "modules-vendor", .when = .vendor, .about = "a root module that calls a remote module, itself or through its local modules" },
};

pub const declaration: sync.Declaration = .{ .files = &file_globs, .rules = &declared_rules };

const declared_rules = rules: {
    var out: [companions.len + 1]sync.Rule = undefined;
    out[0] = .{ .rule = rule, .kind = .required, .when = every_module };
    for (companions, out[1..]) |c, *r| r.* = .{ .rule = c.rule, .kind = .default, .name = c.name, .when = c.about };
    break :rules out;
};

const Target = struct { rule: []const u8, name: []const u8 };

const State = enum { unknown, visiting, yes, no };

const Closure = enum { local, providers, remote };

const Tests = struct {
    runnable: bool = false,
    formatted: std.ArrayList([]const u8) = .empty,
    globs: std.ArrayList([]const u8) = .empty,
};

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

pub fn resolve(a: Allocator, files: []const File, skips: sync.Skips, message: *[]const u8) Error![]const Package {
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
        if (vendorOwner(&vendor_dirs, dir) != null or testsOwner(&dirs, dir) != null) continue;
        const build = try readBuild(a, builds.get(dir), message);
        try parsed.put(a, dir, build);
        try vendor_dirs.put(a, try join(a, dir, build.vendor), dir);
    }

    var by_dir: std.StringArrayHashMapUnmanaged(*Module) = .empty;
    var locks: std.StringHashMapUnmanaged(void) = .empty;
    var vendored: std.StringHashMapUnmanaged(void) = .empty;
    var tests_of: std.StringHashMapUnmanaged(*Tests) = .empty;
    for (files) |f| {
        const dir = dirname(f.path);
        if (vendorOwner(&vendor_dirs, dir) != null) {
            if (std.mem.eql(u8, basename(f.path), manifest_name)) if (vendor_dirs.get(dir)) |owner| try vendored.put(a, owner, {});
            continue;
        }
        if (testsOwner(&dirs, dir)) |owner| {
            const entry = try tests_of.getOrPut(a, owner);
            if (!entry.found_existing) {
                entry.value_ptr.* = try a.create(Tests);
                entry.value_ptr.*.* = .{};
            }
            const tests = entry.value_ptr.*;
            const own_tests = try join(a, owner, tests_dir);
            if (testExtensionOf(f.path) != null and std.mem.eql(u8, dir, own_tests)) tests.runnable = true;
            if (formattedExtensionOf(f.path)) |ext| {
                try tests.formatted.append(a, f.path[if (owner.len == 0) 0 else owner.len + 1..]);
                try tests.globs.append(a, try std.mem.concat(a, u8, &.{ tests_dir, "/**/*", ext }));
            }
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
        const module_dep = try a.dupe(Dep, &.{.{ .target = .{ .dir = m.dir, .name = m.name } }});
        const local = closure(&by_dir, m, .local);
        const providers = local and closure(&by_dir, m, .providers);
        const remote = local and closure(&by_dir, m, .remote);
        const validate_attrs: []const Attr = if (remote) try a.dupe(Attr, &.{.{ .key = "modules", .value = m.vendor }}) else &.{};
        const validates = local and (!providers or locks.contains(m.dir)) and (!remote or vendored.contains(m.dir));
        const tests = tests_of.get(m.dir);
        for (companions) |c| {
            if (skips.has(c.rule, m.dir)) continue;
            const name = existing(m.targets, c.rule, c.name) orelse name: {
                const wanted = switch (c.when) {
                    .every => true,
                    .validate => validates,
                    .tests => validates and tests != null and tests.?.runnable,
                    .root => !called.contains(m.dir),
                    .vendor => remote and !called.contains(m.dir),
                };
                if (!wanted or taken.contains(c.name)) continue;
                try taken.put(a, c.name, {});
                break :name c.name;
            };
            const attrs: []const Attr = if (c.when == .validate or c.when == .tests) validate_attrs else &.{};
            var package: Package = .{ .dir = m.dir, .rule = c.rule, .name = name, .deps = module_dep, .attrs = attrs };
            switch (c.test_srcs) {
                .none => {},
                .all => package.globs = &.{tests_dir ++ "/**"},
                .formatted => if (tests) |found| if (found.formatted.items.len > 0) {
                    package.globs = try sortedUnique(a, found.globs.items);
                    package.files = try sortedUnique(a, found.formatted.items);
                },
            }
            try out.append(a, package);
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

fn testsOwner(dirs: *const std.StringArrayHashMapUnmanaged(void), dir: []const u8) ?[]const u8 {
    var start: usize = 0;
    while (start <= dir.len) {
        const end = std.mem.indexOfScalarPos(u8, dir, start, '/') orelse dir.len;
        if (std.mem.eql(u8, dir[start..end], tests_dir)) {
            const parent = if (start == 0) "" else dir[0 .. start - 1];
            if (dirs.contains(parent)) return parent;
        }
        start = end + 1;
    }
    return null;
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

fn extensionOf(path: []const u8) ?[]const u8 {
    const name = basename(path);
    var found: ?[]const u8 = null;
    for (extensions) |ext| {
        if (name.len > ext.len and std.mem.endsWith(u8, name, ext) and (found == null or ext.len > found.?.len)) found = ext;
    }
    return found;
}

fn testExtensionOf(path: []const u8) ?[]const u8 {
    for (test_extensions) |ext| if (std.mem.endsWith(u8, basename(path), ext) and basename(path).len > ext.len) return ext;
    return null;
}

fn formattedExtensionOf(path: []const u8) ?[]const u8 {
    if (testExtensionOf(path)) |ext| return if (std.mem.eql(u8, ext, ".tftest.hcl")) ext else null;
    const ext = extensionOf(path) orelse return null;
    for (formatted_extensions) |f| if (std.mem.eql(u8, f, ext)) return ext;
    return null;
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
