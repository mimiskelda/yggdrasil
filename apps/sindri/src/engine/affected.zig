const std = @import("std");
const kdl = @import("kdl");
const glob_match = @import("../loader/glob_match.zig");
const path_mod = @import("../loader/path.zig");
const query_graph = @import("query_graph.zig");
const Allocator = std.mem.Allocator;

pub const ChangeKind = enum { added, modified, deleted };

pub const ChangedFile = struct {
    path: []const u8,
    kind: ChangeKind,
    owner_package: ?[]const u8 = null,
};

pub const GitOutputError = error{InvalidGitOutput};

pub fn parseNameStatusZ(allocator: Allocator, out: []const u8) (GitOutputError || Allocator.Error)![]ChangedFile {
    var list: std.ArrayList(ChangedFile) = .empty;
    errdefer list.deinit(allocator);

    var it = std.mem.splitScalar(u8, out, 0);
    while (it.next()) |status| {
        if (status.len == 0) {
            if (it.peek() == null) break;
            return error.InvalidGitOutput;
        }
        const kind: ChangeKind = switch (status[0]) {
            'A' => .added,
            'M', 'T', 'U' => .modified,
            'D' => .deleted,
            else => return error.InvalidGitOutput,
        };
        const path = it.next() orelse return error.InvalidGitOutput;
        if (path.len == 0) return error.InvalidGitOutput;
        try list.append(allocator, .{ .path = path, .kind = kind });
    }
    return list.toOwnedSlice(allocator);
}

pub fn parseNulPathsZ(allocator: Allocator, out: []const u8, kind: ChangeKind) Allocator.Error![]ChangedFile {
    var list: std.ArrayList(ChangedFile) = .empty;
    errdefer list.deinit(allocator);
    var it = std.mem.splitScalar(u8, out, 0);
    while (it.next()) |path| {
        if (path.len == 0) continue;
        try list.append(allocator, .{ .path = path, .kind = kind });
    }
    return list.toOwnedSlice(allocator);
}

fn combineKinds(a: ChangeKind, b: ChangeKind) ChangeKind {
    if (a == b) return a;
    if ((a == .added and b == .deleted) or (a == .deleted and b == .added)) return .modified;
    if (a == .deleted or b == .deleted) return .deleted;
    return .added;
}

pub fn mergeChanges(allocator: Allocator, lists: []const []const ChangedFile) Allocator.Error![]ChangedFile {
    var index = std.StringHashMap(usize).init(allocator);
    defer index.deinit();
    var merged: std.ArrayList(ChangedFile) = .empty;
    errdefer merged.deinit(allocator);

    for (lists) |list| {
        for (list) |cf| {
            const gop = try index.getOrPut(cf.path);
            if (gop.found_existing) {
                const existing = &merged.items[gop.value_ptr.*];
                existing.kind = combineKinds(existing.kind, cf.kind);
                if (existing.owner_package == null) existing.owner_package = cf.owner_package;
            } else {
                gop.value_ptr.* = merged.items.len;
                try merged.append(allocator, cf);
            }
        }
    }

    std.mem.sort(ChangedFile, merged.items, {}, struct {
        fn lessThan(_: void, x: ChangedFile, y: ChangedFile) bool {
            return std.mem.order(u8, x.path, y.path) == .lt;
        }
    }.lessThan);
    return merged.toOwnedSlice(allocator);
}

pub const BaseRefEnv = struct {
    github_base_ref: ?[]const u8 = null,
    gitlab_target: ?[]const u8 = null,
    buildkite_base: ?[]const u8 = null,
};

fn usableBranch(v: ?[]const u8) ?[]const u8 {
    const s = v orelse return null;
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "false")) return null;
    return trimmed;
}

pub fn defaultBaseRef(allocator: Allocator, env: BaseRefEnv) Allocator.Error![]const u8 {
    const branch = usableBranch(env.github_base_ref) orelse
        usableBranch(env.gitlab_target) orelse
        usableBranch(env.buildkite_base) orelse
        "main";
    return std.fmt.allocPrint(allocator, "origin/{s}", .{branch});
}

pub fn firstGlobalInput(changed: []const ChangedFile, patterns: []const []const u8) ?[]const u8 {
    for (changed) |cf| {
        for (patterns) |pat| {
            if (glob_match.match(pat, cf.path)) return cf.path;
        }
    }
    return null;
}

const Hasher = std.hash.Wyhash;

fn hashBytes(h: *Hasher, bytes: []const u8) void {
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, bytes.len, .little);
    h.update(&len_buf);
    h.update(bytes);
}

fn hashOptBytes(h: *Hasher, bytes: ?[]const u8) void {
    if (bytes) |b| {
        h.update(&.{1});
        hashBytes(h, b);
    } else {
        h.update(&.{0});
    }
}

fn hashValue(h: *Hasher, v: kdl.Value) void {
    switch (v) {
        .string => |s| {
            h.update(&.{'s'});
            hashBytes(h, s);
        },
        .integer => |n| {
            h.update(&.{'i'});
            var buf: [16]u8 = undefined;
            std.mem.writeInt(i128, &buf, n, .little);
            h.update(&buf);
        },
        .float => |f| {
            h.update(&.{'f'});
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, @bitCast(f), .little);
            h.update(&buf);
        },
        .boolean => |b| h.update(&.{ 'b', @intFromBool(b) }),
        .null => h.update(&.{'n'}),
    }
}

const SkipChildren = enum { none, tags };

fn fingerprintNode(allocator: Allocator, node: kdl.Node, skip: SkipChildren) Allocator.Error!u64 {
    var h = Hasher.init(0);
    hashBytes(&h, node.name);
    hashOptBytes(&h, node.type_annotation);

    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, node.args.len, .little);
    h.update(&len_buf);
    for (node.args, 0..) |arg, i| {
        hashValue(&h, arg);
        const ann: ?[]const u8 = if (i < node.typed_args.len) node.typed_args[i].type_annotation else null;
        hashOptBytes(&h, ann);
    }

    const props = try allocator.alloc(kdl.Property, node.properties.len);
    defer allocator.free(props);
    var n_props: usize = 0;
    outer: for (node.properties, 0..) |p, i| {
        for (node.properties[i + 1 ..]) |later| {
            if (std.mem.eql(u8, later.key, p.key)) continue :outer;
        }
        props[n_props] = p;
        n_props += 1;
    }
    std.mem.sort(kdl.Property, props[0..n_props], {}, struct {
        fn lessThan(_: void, x: kdl.Property, y: kdl.Property) bool {
            return std.mem.order(u8, x.key, y.key) == .lt;
        }
    }.lessThan);
    std.mem.writeInt(u64, &len_buf, n_props, .little);
    h.update(&len_buf);
    for (props[0..n_props]) |p| {
        hashBytes(&h, p.key);
        hashValue(&h, p.value);
        hashOptBytes(&h, p.type_annotation);
    }

    var n_children: u64 = 0;
    for (node.children) |child| {
        if (skip == .tags and std.mem.eql(u8, child.name, "tags")) continue;
        n_children += 1;
    }
    std.mem.writeInt(u64, &len_buf, n_children, .little);
    h.update(&len_buf);
    for (node.children) |child| {
        if (skip == .tags and std.mem.eql(u8, child.name, "tags")) continue;
        const child_fp = try fingerprintNode(allocator, child, .none);
        var fp_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &fp_buf, child_fp, .little);
        h.update(&fp_buf);
    }
    return h.final();
}

fn targetName(node: kdl.Node) ?[]const u8 {
    if (node.args.len != 1) return null;
    return node.args[0].asString();
}

fn isPackageBlock(node: kdl.Node) bool {
    return node.args.len == 0 and std.mem.eql(u8, node.name, "package");
}

const BuildSummary = struct {
    targets: std.StringArrayHashMapUnmanaged(u64) = .empty,
    others: std.ArrayList(u64) = .empty,
    duplicate: bool = false,

    fn deinit(self: *BuildSummary, allocator: Allocator) void {
        self.targets.deinit(allocator);
        self.others.deinit(allocator);
    }
};

fn summarizeBuild(allocator: Allocator, doc: kdl.Document) Allocator.Error!BuildSummary {
    var s: BuildSummary = .{};
    errdefer s.deinit(allocator);
    for (doc.nodes) |node| {
        if (isPackageBlock(node)) continue;
        if (targetName(node)) |name| {
            const gop = try s.targets.getOrPut(allocator, name);
            if (gop.found_existing) s.duplicate = true;
            gop.value_ptr.* = try fingerprintNode(allocator, node, .tags);
        } else {
            try s.others.append(allocator, try fingerprintNode(allocator, node, .none));
        }
    }
    return s;
}

pub const BuildFileDiff = union(enum) {
    all,
    targets: []const []const u8,
};

pub fn diffBuildFile(allocator: Allocator, old_source: ?[]const u8, new_source: []const u8) Allocator.Error!BuildFileDiff {
    var new_doc = kdl.parse(allocator, new_source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .all,
    };
    defer new_doc.deinit();
    var new_sum = try summarizeBuild(allocator, new_doc);
    defer new_sum.deinit(allocator);
    if (new_sum.duplicate) return .all;

    var old_sum: ?BuildSummary = null;
    var old_doc: ?kdl.Document = null;
    defer if (old_doc) |*d| d.deinit();
    defer if (old_sum) |*s| s.deinit(allocator);
    if (old_source) |src| {
        old_doc = kdl.parse(allocator, src) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .all,
        };
        old_sum = try summarizeBuild(allocator, old_doc.?);
        if (old_sum.?.duplicate) return .all;
        if (!std.mem.eql(u64, old_sum.?.others.items, new_sum.others.items)) return .all;
    }

    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(allocator);
    var it = new_sum.targets.iterator();
    while (it.next()) |entry| {
        const changed = if (old_sum) |*os| blk: {
            const old_fp = os.targets.get(entry.key_ptr.*) orelse break :blk true;
            break :blk old_fp != entry.value_ptr.*;
        } else true;
        if (changed) try names.append(allocator, try allocator.dupe(u8, entry.key_ptr.*));
    }
    sortStrings(names.items);
    return .{ .targets = try names.toOwnedSlice(allocator) };
}

fn workspaceFingerprints(allocator: Allocator, doc: kdl.Document) Allocator.Error![]u64 {
    var list: std.ArrayList(u64) = .empty;
    errdefer list.deinit(allocator);
    for (doc.nodes) |node| {
        if (std.mem.eql(u8, node.name, "tags")) continue;
        if (std.mem.eql(u8, node.name, "plugin")) {
            const kept = try allocator.alloc(kdl.Node, node.children.len);
            defer allocator.free(kept);
            var n: usize = 0;
            for (node.children) |child| if (!std.mem.eql(u8, child.name, "sync")) {
                kept[n] = child;
                n += 1;
            };
            if (n == 0) continue;
            var without_sync = node;
            without_sync.children = kept[0..n];
            try list.append(allocator, try fingerprintNode(allocator, without_sync, .none));
            continue;
        }
        try list.append(allocator, try fingerprintNode(allocator, node, .none));
    }
    return list.toOwnedSlice(allocator);
}

pub fn workspaceChangedIgnoringTags(allocator: Allocator, old_source: ?[]const u8, new_source: []const u8) Allocator.Error!bool {
    const old_src = old_source orelse return true;
    var old_doc = kdl.parse(allocator, old_src) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return true,
    };
    defer old_doc.deinit();
    var new_doc = kdl.parse(allocator, new_source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return true,
    };
    defer new_doc.deinit();

    const a = try workspaceFingerprints(allocator, old_doc);
    defer allocator.free(a);
    const b = try workspaceFingerprints(allocator, new_doc);
    defer allocator.free(b);
    return !std.mem.eql(u64, a, b);
}

pub const IndexTarget = struct {
    label: []const u8,
    package: []const u8,
    srcs: []const []const u8,
    src_globs: []const glob_match.Glob = &.{},
    deps: []const []const u8,
    all_packages: bool = false,
    rule: []const u8 = "",
    defines_store: bool = false,
};

pub const BuildFileChange = struct {
    package: []const u8,
    diff: BuildFileDiff,
};

fn sortStrings(items: [][]const u8) void {
    std.mem.sort([]const u8, items, {}, path_mod.lessThanStr);
}

fn targetNameOf(label: []const u8) []const u8 {
    const idx = std.mem.findScalarLast(u8, label, ':') orelse return label;
    return label[idx + 1 ..];
}

pub fn directlyAffected(
    allocator: Allocator,
    targets: []const IndexTarget,
    changed: []const ChangedFile,
    build_changes: []const BuildFileChange,
) Allocator.Error![]const []const u8 {
    var under = std.StringHashMap(std.ArrayList(usize)).init(allocator);
    defer {
        var vit = under.valueIterator();
        while (vit.next()) |l| l.deinit(allocator);
        under.deinit();
    }
    for (changed, 0..) |cf, ci| {
        try indexChangedUnder(allocator, &under, "", ci);
        var from: usize = 1;
        while (from < cf.path.len) {
            const slash = std.mem.findScalarPos(u8, cf.path, from, '/') orelse break;
            try indexChangedUnder(allocator, &under, cf.path[0..slash], ci);
            from = slash + 1;
        }
    }

    const hit = try allocator.alloc(bool, targets.len);
    defer allocator.free(hit);
    @memset(hit, false);
    const listed = try allocator.alloc(bool, changed.len);
    defer allocator.free(listed);
    @memset(listed, false);

    for (targets, 0..) |t, ti| {
        const in_package = under.get(t.package) orelse continue;
        for (in_package.items) |ci| {
            const path = changed[ci].path;
            const rel = if (t.package.len == 0) path else path[t.package.len + 1 ..];
            for (t.srcs) |src| if (std.mem.eql(u8, src, rel)) {
                hit[ti] = true;
                listed[ci] = true;
                break;
            };
        }
    }

    for (changed, listed) |cf, is_listed| {
        if (cf.kind == .deleted) markGlobMatches(targets, cf.path, hit);
        if (path_mod.isBuildFile(cf.path) or is_listed or cf.kind != .deleted) continue;
        if (cf.owner_package) |pkg| {
            for (targets, 0..) |t, ti| {
                if (std.mem.eql(u8, t.package, pkg)) hit[ti] = true;
            }
        }
    }

    for (build_changes) |bc| {
        for (targets, 0..) |t, ti| {
            if (!std.mem.eql(u8, t.package, bc.package)) continue;
            switch (bc.diff) {
                .all => hit[ti] = true,
                .targets => |names| {
                    const name = targetNameOf(t.label);
                    for (names) |n| {
                        if (std.mem.eql(u8, n, name)) {
                            hit[ti] = true;
                            break;
                        }
                    }
                },
            }
        }
    }

    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);
    for (targets, 0..) |t, ti| {
        if (hit[ti]) try out.append(allocator, t.label);
    }
    sortStrings(out.items);
    return dedupeSorted(allocator, &out);
}

fn indexChangedUnder(allocator: Allocator, under: *std.StringHashMap(std.ArrayList(usize)), package: []const u8, ci: usize) Allocator.Error!void {
    const gop = try under.getOrPut(package);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    try gop.value_ptr.append(allocator, ci);
}

fn markGlobMatches(targets: []const IndexTarget, path: []const u8, hit: []bool) void {
    for (targets, 0..) |t, ti| {
        if (hit[ti] or t.src_globs.len == 0) continue;
        const rel = if (t.package.len == 0)
            path
        else if (path.len > t.package.len and path[t.package.len] == '/' and std.mem.startsWith(u8, path, t.package))
            path[t.package.len + 1 ..]
        else
            continue;
        for (t.src_globs) |g| if (g.matchesPath(rel)) {
            hit[ti] = true;
            break;
        };
    }
}

fn dedupeSorted(allocator: Allocator, list: *std.ArrayList([]const u8)) Allocator.Error![]const []const u8 {
    var w: usize = 0;
    for (list.items, 0..) |item, i| {
        if (i > 0 and std.mem.eql(u8, item, list.items[w - 1])) continue;
        list.items[w] = item;
        w += 1;
    }
    list.shrinkRetainingCapacity(w);
    return list.toOwnedSlice(allocator);
}

pub fn affectedAmong(
    allocator: Allocator,
    targets: []const IndexTarget,
    direct: []const []const u8,
    candidates: []const []const u8,
) Allocator.Error![]const []const u8 {
    var graph = try ReverseGraph.init(allocator, targets);
    defer graph.deinit(allocator);

    var direct_set = std.StringHashMap(void).init(allocator);
    defer direct_set.deinit();
    for (direct) |d| try direct_set.put(d, {});

    const marked = try allocator.alloc(bool, targets.len);
    defer allocator.free(marked);
    @memset(marked, false);
    for (direct) |d| {
        if (graph.by_label.get(d)) |ti| marked[ti] = true;
    }
    try graph.markDependents(allocator, marked);

    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);
    for (candidates) |c| {
        const is_affected = direct_set.contains(c) or if (graph.by_label.get(c)) |ti| marked[ti] else false;
        if (is_affected) try out.append(allocator, c);
    }
    sortStrings(out.items);
    return dedupeSorted(allocator, &out);
}

const ReverseGraph = struct {
    by_label: std.StringHashMap(usize),
    rdeps: []std.ArrayList(usize),

    fn init(allocator: Allocator, targets: []const IndexTarget) Allocator.Error!ReverseGraph {
        var by_label = std.StringHashMap(usize).init(allocator);
        errdefer by_label.deinit();
        for (targets, 0..) |t, ti| try by_label.put(t.label, ti);
        const rdeps = try allocator.alloc(std.ArrayList(usize), targets.len);
        @memset(rdeps, .empty);
        var g: ReverseGraph = .{ .by_label = by_label, .rdeps = rdeps };
        errdefer g.deinit(allocator);
        for (targets, 0..) |t, ti| {
            for (t.deps) |dep| {
                const di = by_label.get(dep) orelse continue;
                try rdeps[di].append(allocator, ti);
            }
        }
        return g;
    }

    fn deinit(self: *ReverseGraph, allocator: Allocator) void {
        for (self.rdeps) |*r| r.deinit(allocator);
        allocator.free(self.rdeps);
        self.by_label.deinit();
    }

    fn markDependents(self: *const ReverseGraph, allocator: Allocator, marked: []bool) Allocator.Error!void {
        var queue: std.ArrayList(usize) = .empty;
        defer queue.deinit(allocator);
        for (marked, 0..) |m, ti| if (m) try queue.append(allocator, ti);
        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            for (self.rdeps[queue.items[head]].items) |dependent| {
                if (marked[dependent]) continue;
                marked[dependent] = true;
                try queue.append(allocator, dependent);
            }
        }
    }
};

pub const BunChange = union(enum) {
    packages: []const []const u8,
    global: []const u8,
};

fn hashLen(h: *Hasher, n: usize) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, n, .little);
    h.update(&buf);
}

fn hashJson(h: *Hasher, v: std.json.Value) void {
    switch (v) {
        .null => h.update("n"),
        .bool => |b| h.update(&.{ 'b', @intFromBool(b) }),
        .integer => |n| {
            h.update("i");
            var buf: [8]u8 = undefined;
            std.mem.writeInt(i64, &buf, n, .little);
            h.update(&buf);
        },
        .float => |f| {
            h.update("f");
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, @bitCast(f), .little);
            h.update(&buf);
        },
        .number_string => |s| {
            h.update("d");
            hashBytes(h, s);
        },
        .string => |s| {
            h.update("s");
            hashBytes(h, s);
        },
        .array => |arr| {
            h.update("a");
            hashLen(h, arr.items.len);
            for (arr.items) |item| hashJson(h, item);
        },
        .object => |obj| {
            h.update("o");
            hashLen(h, obj.count());
            var sum: u64 = 0;
            var it = obj.iterator();
            while (it.next()) |e| {
                var eh = Hasher.init(0);
                hashBytes(&eh, e.key_ptr.*);
                hashJson(&eh, e.value_ptr.*);
                sum +%= eh.final();
            }
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, sum, .little);
            h.update(&buf);
        },
    }
}

fn jsonFingerprint(v: std.json.Value) u64 {
    var h = Hasher.init(0);
    hashJson(&h, v);
    return h.final();
}

fn installedName(key: []const u8) []const u8 {
    const last = std.mem.findScalarLast(u8, key, '/') orelse return key;
    const before = key[0..last];
    const prev = if (std.mem.findScalarLast(u8, before, '/')) |i| i + 1 else 0;
    if (prev < before.len and before[prev] == '@') return key[prev..];
    return key[last + 1 ..];
}

const LockWorkspace = struct {
    fingerprint: u64,
    deps: std.ArrayList([]const u8) = .empty,
};

const LockName = struct {
    fingerprint: u64 = 0,
    deps: std.ArrayList([]const u8) = .empty,
    links: std.ArrayList([]const u8) = .empty,
};

const LockSide = struct {
    top: std.StringArrayHashMapUnmanaged(u64) = .empty,
    workspaces: std.StringArrayHashMapUnmanaged(LockWorkspace) = .empty,
    workspace_by_name: std.StringHashMapUnmanaged([]const u8) = .empty,
    names: std.StringHashMapUnmanaged(LockName) = .empty,
};

const workspace_dep_fields = [_][]const u8{ "dependencies", "devDependencies", "optionalDependencies", "peerDependencies" };
const package_dep_fields = [_][]const u8{ "dependencies", "optionalDependencies", "peerDependencies" };

const Unattributable = error{Unattributable} || Allocator.Error;

fn appendDepNames(a: Allocator, out: *std.ArrayList([]const u8), obj: std.json.ObjectMap, fields: []const []const u8, reason: *[]const u8, what: []const u8) Unattributable!void {
    for (fields) |field| {
        const v = obj.get(field) orelse continue;
        if (v != .object) {
            reason.* = try std.fmt.allocPrint(a, "\"{s}\": \"{s}\" is not an object", .{ what, field });
            return error.Unattributable;
        }
        for (v.object.keys()) |name| try out.append(a, name);
    }
}

fn parseLockDocument(a: Allocator, bytes: []const u8, reason: *[]const u8) Unattributable!std.json.ObjectMap {
    const json = try stripTrailingCommas(a, bytes);
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            reason.* = try std.fmt.allocPrint(a, "not valid JSON ({s})", .{@errorName(err)});
            return error.Unattributable;
        },
    };
    if (root != .object) {
        reason.* = "top level is not an object";
        return error.Unattributable;
    }
    const version = root.object.get("lockfileVersion") orelse {
        reason.* = "missing \"lockfileVersion\"";
        return error.Unattributable;
    };
    if (version != .integer) {
        reason.* = "\"lockfileVersion\" is not an integer";
        return error.Unattributable;
    }
    if (version.integer != 1 and version.integer != 2) {
        reason.* = try std.fmt.allocPrint(a, "unsupported lockfileVersion {d} (expected 1 or 2)", .{version.integer});
        return error.Unattributable;
    }
    return root.object;
}

fn stripTrailingCommas(a: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    const out = try a.alloc(u8, bytes.len);
    var n: usize = 0;
    var in_string = false;
    var escaped = false;
    for (bytes, 0..) |c, i| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
        } else if (c == '"') {
            in_string = true;
        } else if (c == ',') {
            var j = i + 1;
            while (j < bytes.len and std.mem.findScalar(u8, " \t\r\n", bytes[j]) != null) j += 1;
            if (j < bytes.len and (bytes[j] == '}' or bytes[j] == ']')) continue;
        }
        out[n] = c;
        n += 1;
    }
    return out[0..n];
}

fn loadLockSide(a: Allocator, bytes: []const u8, reason: *[]const u8) Unattributable!LockSide {
    const root = try parseLockDocument(a, bytes, reason);
    var side: LockSide = .{};
    var it = root.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        if (std.mem.eql(u8, key, "workspaces") or std.mem.eql(u8, key, "packages")) continue;
        try side.top.put(a, key, jsonFingerprint(e.value_ptr.*));
    }

    const workspaces = root.get("workspaces") orelse {
        reason.* = "missing \"workspaces\"";
        return error.Unattributable;
    };
    if (workspaces != .object) {
        reason.* = "\"workspaces\" is not an object";
        return error.Unattributable;
    }
    var wit = workspaces.object.iterator();
    while (wit.next()) |e| {
        const path = e.key_ptr.*;
        const v = e.value_ptr.*;
        if (v != .object) {
            reason.* = try std.fmt.allocPrint(a, "workspace \"{s}\" is not an object", .{path});
            return error.Unattributable;
        }
        var ws: LockWorkspace = .{ .fingerprint = jsonFingerprint(v) };
        try appendDepNames(a, &ws.deps, v.object, &workspace_dep_fields, reason, path);
        try side.workspaces.put(a, path, ws);
        if (v.object.get("name")) |n| {
            if (n == .string) try side.workspace_by_name.put(a, n.string, path);
        }
    }

    const packages = root.get("packages") orelse {
        reason.* = "missing \"packages\"";
        return error.Unattributable;
    };
    if (packages != .object) {
        reason.* = "\"packages\" is not an object";
        return error.Unattributable;
    }
    var pit = packages.object.iterator();
    while (pit.next()) |e| {
        const key = e.key_ptr.*;
        const v = e.value_ptr.*;
        if (v != .array or v.array.items.len == 0 or v.array.items[0] != .string) {
            reason.* = try std.fmt.allocPrint(a, "package \"{s}\": expected an array starting with \"<name>@<version>\"", .{key});
            return error.Unattributable;
        }
        const gop = try side.names.getOrPut(a, installedName(key));
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const group = gop.value_ptr;
        var eh = Hasher.init(0);
        hashBytes(&eh, key);
        hashJson(&eh, v);
        group.fingerprint +%= eh.final();

        const id = v.array.items[0].string;
        if (id.len > 1) {
            if (std.mem.findScalarLast(u8, id[1..], '@')) |at| {
                const resolution = id[at + 2 ..];
                if (std.mem.startsWith(u8, resolution, "workspace:"))
                    try group.links.append(a, resolution["workspace:".len..]);
            }
        }
        for (v.array.items[1..]) |item| {
            if (item != .object) continue;
            try appendDepNames(a, &group.deps, item.object, &package_dep_fields, reason, key);
            break;
        }
    }
    return side;
}

const LockNode = struct { is_path: bool, key: []const u8 };

const LockEdges = std.StringHashMapUnmanaged(std.ArrayList(LockNode));

fn addLockEdge(a: Allocator, into: *LockEdges, to: []const u8, from: LockNode) Allocator.Error!void {
    const gop = try into.getOrPut(a, to);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    try gop.value_ptr.append(a, from);
}

fn deinitLockEdges(a: Allocator, edges: *LockEdges) void {
    var it = edges.valueIterator();
    while (it.next()) |l| l.deinit(a);
    edges.deinit(a);
}

fn visitLockNode(a: Allocator, node: LockNode, seen_names: *std.StringHashMapUnmanaged(void), seen_paths: *std.StringHashMapUnmanaged(void), queue: *std.ArrayList(LockNode)) Allocator.Error!void {
    const seen = if (node.is_path) seen_paths else seen_names;
    if ((try seen.getOrPut(a, node.key)).found_existing) return;
    try queue.append(a, node);
}

fn workspacesReachingChange(
    a: Allocator,
    side: *const LockSide,
    changed_names: *const std.StringHashMapUnmanaged(void),
    changed_workspaces: *const std.StringHashMapUnmanaged(void),
) Allocator.Error!std.StringHashMapUnmanaged(void) {
    var into_name: LockEdges = .empty;
    defer deinitLockEdges(a, &into_name);
    var into_path: LockEdges = .empty;
    defer deinitLockEdges(a, &into_path);
    for (side.workspaces.keys(), side.workspaces.values()) |path, ws| {
        for (ws.deps.items) |d| try addLockEdge(a, &into_name, d, .{ .is_path = true, .key = path });
    }
    var wit = side.workspace_by_name.iterator();
    while (wit.next()) |e| try addLockEdge(a, &into_path, e.value_ptr.*, .{ .is_path = false, .key = e.key_ptr.* });
    var nit = side.names.iterator();
    while (nit.next()) |e| {
        const from: LockNode = .{ .is_path = false, .key = e.key_ptr.* };
        for (e.value_ptr.deps.items) |d| try addLockEdge(a, &into_name, d, from);
        for (e.value_ptr.links.items) |path| try addLockEdge(a, &into_path, path, from);
    }

    var seen_names: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_names.deinit(a);
    var seen_paths: std.StringHashMapUnmanaged(void) = .empty;
    errdefer seen_paths.deinit(a);
    var queue: std.ArrayList(LockNode) = .empty;
    defer queue.deinit(a);
    var cit = changed_names.keyIterator();
    while (cit.next()) |k| try visitLockNode(a, .{ .is_path = false, .key = k.* }, &seen_names, &seen_paths, &queue);
    var pit = changed_workspaces.keyIterator();
    while (pit.next()) |k| try visitLockNode(a, .{ .is_path = true, .key = k.* }, &seen_names, &seen_paths, &queue);
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const node = queue.items[head];
        const into = if (node.is_path) &into_path else &into_name;
        const sources = into.get(node.key) orelse continue;
        for (sources.items) |from| try visitLockNode(a, from, &seen_names, &seen_paths, &queue);
    }
    return seen_paths;
}

pub fn diffBunLockfile(allocator: Allocator, old_source: ?[]const u8, new_source: ?[]const u8) Allocator.Error!BunChange {
    const old_src = old_source orelse return .{ .global = "the lockfile is new" };
    const new_src = new_source orelse return .{ .global = "the lockfile was deleted" };
    var reason: []const u8 = "";
    const base = loadLockSide(allocator, old_src, &reason) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unattributable => return .{ .global = try std.fmt.allocPrint(allocator, "cannot read the base version: {s}", .{reason}) },
    };
    const head = loadLockSide(allocator, new_src, &reason) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unattributable => return .{ .global = try std.fmt.allocPrint(allocator, "cannot read it: {s}", .{reason}) },
    };

    for (head.top.keys(), head.top.values()) |key, fp| {
        const old_fp = base.top.get(key);
        if (old_fp == null or old_fp.? != fp) return .{ .global = try std.fmt.allocPrint(allocator, "\"{s}\" changed", .{key}) };
    }
    for (base.top.keys()) |key| {
        if (!head.top.contains(key)) return .{ .global = try std.fmt.allocPrint(allocator, "\"{s}\" changed", .{key}) };
    }

    var changed_names: std.StringHashMapUnmanaged(void) = .empty;
    var bit = base.names.iterator();
    while (bit.next()) |e| {
        const other = head.names.get(e.key_ptr.*);
        if (other == null or other.?.fingerprint != e.value_ptr.fingerprint) try changed_names.put(allocator, e.key_ptr.*, {});
    }
    var hit = head.names.iterator();
    while (hit.next()) |e| {
        if (!base.names.contains(e.key_ptr.*)) try changed_names.put(allocator, e.key_ptr.*, {});
    }

    var changed_workspaces: std.StringHashMapUnmanaged(void) = .empty;
    for (base.workspaces.keys(), base.workspaces.values()) |path, ws| {
        const other = head.workspaces.get(path);
        if (other == null or other.?.fingerprint != ws.fingerprint) try changed_workspaces.put(allocator, path, {});
    }
    for (head.workspaces.keys()) |path| {
        if (!base.workspaces.contains(path)) try changed_workspaces.put(allocator, path, {});
    }

    var base_reach = try workspacesReachingChange(allocator, &base, &changed_names, &changed_workspaces);
    defer base_reach.deinit(allocator);
    var head_reach = try workspacesReachingChange(allocator, &head, &changed_names, &changed_workspaces);
    defer head_reach.deinit(allocator);

    var out: std.ArrayList([]const u8) = .empty;
    for ([_]*const LockSide{ &base, &head }, 0..) |side, si| {
        for (side.workspaces.keys()) |path| {
            if (si == 1 and base.workspaces.contains(path)) continue;
            if (base_reach.contains(path) or head_reach.contains(path)) try out.append(allocator, path);
        }
    }
    sortStrings(out.items);
    return .{ .packages = try out.toOwnedSlice(allocator) };
}

pub fn diffRootManifest(allocator: Allocator, old_source: ?[]const u8, new_source: ?[]const u8) Allocator.Error!BunChange {
    const old_src = old_source orelse return .{ .global = "the root manifest is new" };
    const new_src = new_source orelse return .{ .global = "the root manifest was deleted" };
    const old_v = std.json.parseFromSliceLeaky(std.json.Value, allocator, old_src, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .global = "the base version is not valid JSON" },
    };
    const new_v = std.json.parseFromSliceLeaky(std.json.Value, allocator, new_src, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .global = "it is not valid JSON" },
    };
    if (jsonFingerprint(old_v) == jsonFingerprint(new_v)) return .{ .packages = &.{} };
    const root = try allocator.alloc([]const u8, 1);
    root[0] = "";
    return .{ .packages = root };
}

fn isAtOrBelow(pkg: []const u8, dir: []const u8) bool {
    if (dir.len == 0) return true;
    if (!std.mem.startsWith(u8, pkg, dir)) return false;
    return pkg.len == dir.len or pkg[dir.len] == '/';
}

fn listsSrc(t: IndexTarget, path: []const u8) bool {
    for (t.srcs) |src| if (query_graph.isPackageSrc(path, t.package, src)) return true;
    return false;
}

pub fn bunAffected(
    allocator: Allocator,
    targets: []const IndexTarget,
    input: []const u8,
    packages: []const []const u8,
) Allocator.Error![]const []const u8 {
    return pluginAffected(allocator, targets, &.{.{ .path = input, .kind = .modified }}, packages, &.{});
}

fn markReaders(targets: []const IndexTarget, cf: ChangedFile, marked: []bool) void {
    var listed = false;
    for (targets, marked) |t, *m| {
        m.* = listsSrc(t, cf.path);
        listed = listed or m.*;
    }
    if (cf.kind != .deleted) return;
    markGlobMatches(targets, cf.path, marked);
    if (listed or path_mod.isBuildFile(cf.path)) return;
    const pkg = cf.owner_package orelse return;
    for (targets, marked) |t, *m| {
        if (std.mem.eql(u8, t.package, pkg)) m.* = true;
    }
}

pub fn pluginAffected(
    allocator: Allocator,
    targets: []const IndexTarget,
    inputs: []const ChangedFile,
    packages: []const []const u8,
    labels: []const []const u8,
) Allocator.Error![]const []const u8 {
    if (packages.len == 0 and labels.len == 0) return &.{};
    var graph = try ReverseGraph.init(allocator, targets);
    defer graph.deinit(allocator);

    const reads = try allocator.alloc(bool, targets.len);
    defer allocator.free(reads);
    @memset(reads, false);
    const marked = try allocator.alloc(bool, targets.len);
    defer allocator.free(marked);
    for (inputs) |input| {
        markReaders(targets, input, marked);
        for (reads, marked) |*r, m| r.* = r.* or m;
    }
    const in_scope = try allocator.alloc(bool, targets.len);
    defer allocator.free(in_scope);
    for (targets, in_scope) |t, *s| {
        s.* = t.all_packages or path_mod.containsStr(labels, t.label);
        for (packages) |p| {
            if (s.*) break;
            if (isAtOrBelow(t.package, p)) s.* = true;
        }
    }
    try graph.markDependents(allocator, reads);
    try graph.markDependents(allocator, in_scope);

    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);
    for (targets, reads, in_scope) |t, r, s| {
        if (r and s) try out.append(allocator, t.label);
    }
    sortStrings(out.items);
    return dedupeSorted(allocator, &out);
}

pub const Reader = struct {
    target: usize,
    reads: []const []const u8,
};

pub fn readersOf(allocator: Allocator, targets: []const IndexTarget, inputs: []const ChangedFile) Allocator.Error![]const Reader {
    var graph = try ReverseGraph.init(allocator, targets);
    defer graph.deinit(allocator);
    const reads = try allocator.alloc(std.ArrayList([]const u8), targets.len);
    defer allocator.free(reads);
    @memset(reads, .empty);
    errdefer for (reads) |*r| r.deinit(allocator);
    const marked = try allocator.alloc(bool, targets.len);
    defer allocator.free(marked);
    for (inputs) |input| {
        markReaders(targets, input, marked);
        try graph.markDependents(allocator, marked);
        for (marked, reads) |m, *r| if (m) try r.append(allocator, input.path);
    }
    var order: std.ArrayList(usize) = .empty;
    defer order.deinit(allocator);
    for (reads, 0..) |r, ti| if (r.items.len > 0) try order.append(allocator, ti);
    std.mem.sort(usize, order.items, targets, struct {
        fn lessThan(ts: []const IndexTarget, x: usize, y: usize) bool {
            return std.mem.order(u8, ts[x].label, ts[y].label) == .lt;
        }
    }.lessThan);
    const out = try allocator.alloc(Reader, order.items.len);
    errdefer allocator.free(out);
    for (out, order.items) |*o, ti| o.* = .{ .target = ti, .reads = try reads[ti].toOwnedSlice(allocator) };
    for (reads) |*r| r.deinit(allocator);
    return out;
}

const testing = std.testing;

fn expectStrings(expected: []const []const u8, actual: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try testing.expectEqualStrings(e, a);
}

fn expectTargets(expected: []const []const u8, diff: BuildFileDiff) !void {
    switch (diff) {
        .all => return error.TestExpectedTargets,
        .targets => |names| try expectStrings(expected, names),
    }
}

test "parseNameStatusZ maps git status letters and borrows paths" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const out = "M\x00src/a.zig\x00A\x00new file.txt\x00D\x00gone.zig\x00T\x00link\x00U\x00conflict.zig\x00";
    const files = try parseNameStatusZ(a, out);
    try testing.expectEqual(@as(usize, 5), files.len);
    try testing.expectEqualStrings("src/a.zig", files[0].path);
    try testing.expectEqual(ChangeKind.modified, files[0].kind);
    try testing.expectEqualStrings("new file.txt", files[1].path);
    try testing.expectEqual(ChangeKind.added, files[1].kind);
    try testing.expectEqual(ChangeKind.deleted, files[2].kind);
    try testing.expectEqual(ChangeKind.modified, files[3].kind);
    try testing.expectEqual(ChangeKind.modified, files[4].kind);
    try testing.expect(files[0].owner_package == null);

    try testing.expectEqual(@as(usize, 0), (try parseNameStatusZ(a, "")).len);
    try testing.expectError(error.InvalidGitOutput, parseNameStatusZ(a, "M\x00"));
    try testing.expectError(error.InvalidGitOutput, parseNameStatusZ(a, "X\x00path\x00"));
}

test "parseNulPathsZ reads untracked paths" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const files = try parseNulPathsZ(arena.allocator(), "a.txt\x00dir/b c.zig\x00", .added);
    try testing.expectEqual(@as(usize, 2), files.len);
    try testing.expectEqualStrings("dir/b c.zig", files[1].path);
    try testing.expectEqual(ChangeKind.added, files[1].kind);
    try testing.expectEqual(@as(usize, 0), (try parseNulPathsZ(arena.allocator(), "", .added)).len);
}

test "mergeChanges dedupes by path, combines kinds, and sorts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const committed = [_]ChangedFile{
        .{ .path = "z.txt", .kind = .modified },
        .{ .path = "re.txt", .kind = .deleted, .owner_package = "pkg" },
        .{ .path = "new.zig", .kind = .added },
        .{ .path = "both.zig", .kind = .modified },
    };
    const worktree = [_]ChangedFile{
        .{ .path = "re.txt", .kind = .added },
        .{ .path = "new.zig", .kind = .modified },
        .{ .path = "both.zig", .kind = .deleted },
        .{ .path = "a.txt", .kind = .added },
    };
    const merged = try mergeChanges(arena.allocator(), &.{ &committed, &worktree });
    try testing.expectEqual(@as(usize, 5), merged.len);
    try testing.expectEqualStrings("a.txt", merged[0].path);
    try testing.expectEqualStrings("both.zig", merged[1].path);
    try testing.expectEqual(ChangeKind.deleted, merged[1].kind);
    try testing.expectEqualStrings("new.zig", merged[2].path);
    try testing.expectEqual(ChangeKind.added, merged[2].kind);
    try testing.expectEqualStrings("re.txt", merged[3].path);
    try testing.expectEqual(ChangeKind.modified, merged[3].kind);
    try testing.expectEqualStrings("pkg", merged[3].owner_package.?);
    try testing.expectEqualStrings("z.txt", merged[4].path);
}

test "defaultBaseRef precedence across CI providers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("origin/main", try defaultBaseRef(a, .{}));
    try testing.expectEqualStrings("origin/develop", try defaultBaseRef(a, .{ .github_base_ref = "develop", .gitlab_target = "x", .buildkite_base = "y" }));
    try testing.expectEqualStrings("origin/x", try defaultBaseRef(a, .{ .github_base_ref = "", .gitlab_target = "x", .buildkite_base = "y" }));
    try testing.expectEqualStrings("origin/y", try defaultBaseRef(a, .{ .buildkite_base = "y" }));
    try testing.expectEqualStrings("origin/main", try defaultBaseRef(a, .{ .buildkite_base = "false" }));
}

test "firstGlobalInput reports the first matching changed path" {
    const patterns = [_][]const u8{ "WORKSPACE.kdl", "libs/zig/build-rules/**", "mise.toml" };
    const none = [_]ChangedFile{
        .{ .path = "apps/sindri/src/main.zig", .kind = .modified },
        .{ .path = "libs/roc/other/x.roc", .kind = .modified },
        .{ .path = "apps/WORKSPACE.kdl", .kind = .modified },
    };
    try testing.expect(firstGlobalInput(&none, &patterns) == null);
    const some = [_]ChangedFile{
        .{ .path = "apps/sindri/src/main.zig", .kind = .modified },
        .{ .path = "libs/zig/build-rules/rules/zig.roc", .kind = .deleted },
        .{ .path = "mise.toml", .kind = .modified },
    };
    try testing.expectEqualStrings("libs/zig/build-rules/rules/zig.roc", firstGlobalInput(&some, &patterns).?);
}

test "diffBuildFile ignores tags, package block, formatting, comments, and target order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old =
        \\package { tags "team-a" }
        \\zig_library "lib" {
        \\    srcs "a.zig" "b.zig"
        \\    deps "//libs/zig/kdl:lib"
        \\    tags "fast"
        \\}
        \\zig_test "test" visibility="public" opt="fast" { srcs "t.zig"; }
    ;
    const new =
        \\// a comment
        \\package {
        \\    tags "team-b" "core"
        \\}
        \\zig_test "test"   opt="fast" visibility="public" {
        \\    srcs "t.zig" /* inline */
        \\}
        \\zig_library "lib" {
        \\    tags "slow"
        \\    srcs "a.zig" \
        \\         "b.zig"
        \\    deps "//libs/zig/kdl:lib"
        \\}
    ;
    try expectTargets(&.{}, try diffBuildFile(a, old, new));
}

test "diffBuildFile catches attr, srcs, deps, and rule changes plus new targets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old =
        \\zig_library "attr" { opt "debug" }
        \\zig_library "srcs" { srcs "a.zig" "b.zig" }
        \\zig_library "deps" { deps ":x" }
        \\zig_library "rule" { srcs "r.zig" }
        \\zig_library "same" { srcs "s.zig" }
        \\zig_library "removed" { srcs "gone.zig" }
    ;
    const new =
        \\zig_library "attr" { opt "release" }
        \\zig_library "srcs" { srcs "b.zig" "a.zig" }
        \\zig_library "deps" { deps ":x" ":y" }
        \\zig_test "rule" { srcs "r.zig" }
        \\zig_library "same" { srcs "s.zig" }
        \\zig_library "fresh" { srcs "f.zig" }
    ;
    try expectTargets(&.{ "attr", "deps", "fresh", "rule", "srcs" }, try diffBuildFile(a, old, new));
}

test "diffBuildFile handles new files and parse failures" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\package { tags "x" }
        \\zig_library "b" {}
        \\zig_library "a" {}
    ;
    try expectTargets(&.{ "a", "b" }, try diffBuildFile(a, null, src));
    try testing.expect(try diffBuildFile(a, "zig_library \"a\" {", src) == .all);
    try testing.expect(try diffBuildFile(a, src, "zig_library \"a\" {") == .all);
}

test "a toolchain pin change in WORKSPACE.kdl affects every target, like Sindri's own sources" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pin =
        \\toolchain "bun" version="1.0" strip_components=1 {{
        \\    path "bin"
        \\    platform os="linux" arch="x86_64" url="https://e.invalid/b.tgz" sha256="{s}"
        \\}}
    ;
    const old = try std.fmt.allocPrint(a, pin, .{"1111111111111111111111111111111111111111111111111111111111111111"});
    const repinned = try std.fmt.allocPrint(a, pin, .{"2222222222222222222222222222222222222222222222222222222222222222"});
    const reformatted = try std.fmt.allocPrint(a, "// pinned\n" ++ pin, .{"1111111111111111111111111111111111111111111111111111111111111111"});
    try testing.expect(try workspaceChangedIgnoringTags(a, old, repinned));
    try testing.expect(!try workspaceChangedIgnoringTags(a, old, reformatted));
}

test "workspaceChangedIgnoringTags ignores the tag vocabulary only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old =
        \\workspace "mono"
        \\tags { tag "fast"; }
        \\toolchain "zig" version="0.17.0"
    ;
    const retagged =
        \\workspace   "mono" // comment
        \\tags {
        \\    tag "fast"
        \\    tag "slow"
        \\}
        \\toolchain "zig" version="0.17.0"
    ;
    const bumped =
        \\workspace "mono"
        \\tags { tag "fast"; }
        \\toolchain "zig" version="0.18.0"
    ;
    try testing.expect(!try workspaceChangedIgnoringTags(a, old, retagged));
    const synced = old ++ "\nplugin \"ts\" wasm=\"r.wasm\" {\n    sync { include \"**\"; }\n}\n";
    try testing.expect(!try workspaceChangedIgnoringTags(a, old, synced));
    const resynced = old ++ "\nplugin \"ts\" url=\"https://e.invalid/r2.wasm\" sha256=\"2222222222222222222222222222222222222222222222222222222222222222\" {\n    sync { include \"apps/**\"; }\n}\n";
    try testing.expect(!try workspaceChangedIgnoringTags(a, synced, resynced));
    try testing.expect(try workspaceChangedIgnoringTags(a, old, bumped));
    try testing.expect(try workspaceChangedIgnoringTags(a, null, old));
    try testing.expect(try workspaceChangedIgnoringTags(a, old, "workspace {"));
}

test "workspaceChangedIgnoringTags counts a plugin with a store, whose url and sha256 change action keys" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plugin =
        \\plugin "tf" url="https://e.invalid/tf-{s}.wasm" sha256="{s}" {{
        \\    sync {{ include "{s}"; }}
        \\    store "tf_live" {{
        \\        lockfile "infra/live/.terraform.lock.hcl"
        \\    }}
        \\}}
        \\
    ;
    const one = "1111111111111111111111111111111111111111111111111111111111111111";
    const old = try std.fmt.allocPrint(a, plugin, .{ "1", one, "infra/**" });
    const rescoped = try std.fmt.allocPrint(a, plugin, .{ "1", one, "apps/**" });
    const repinned = try std.fmt.allocPrint(a, plugin, .{ "2", "2222222222222222222222222222222222222222222222222222222222222222", "infra/**" });
    try testing.expect(!try workspaceChangedIgnoringTags(a, old, rescoped));
    try testing.expect(try workspaceChangedIgnoringTags(a, old, repinned));
    try testing.expect(try workspaceChangedIgnoringTags(a, null, old));
    const storeless = "plugin \"tf\" url=\"https://e.invalid/tf-1.wasm\" sha256=\"" ++ one ++ "\" {\n    sync { include \"infra/**\"; }\n}\n";
    try testing.expect(try workspaceChangedIgnoringTags(a, old, storeless));
}

const sample_targets = [_]IndexTarget{
    .{ .label = "//:root", .package = "", .srcs = &.{"root.txt"}, .deps = &.{} },
    .{ .label = "//libs/a:lib", .package = "libs/a", .srcs = &.{ "src/a.zig", "src/shared.zig" }, .deps = &.{} },
    .{ .label = "//libs/a:test", .package = "libs/a", .srcs = &.{ "test/a_test.zig", "src/shared.zig" }, .deps = &.{"//libs/a:lib"} },
    .{ .label = "//libs/b:lib", .package = "libs/b", .srcs = &.{"b.zig"}, .deps = &.{"//libs/a:lib"} },
    .{ .label = "//apps/x:bin", .package = "apps/x", .srcs = &.{"main.zig"}, .deps = &.{ "//libs/b:lib", "//external:thing" } },
    .{ .label = "//apps/y:bin", .package = "apps/y", .srcs = &.{"main.zig"}, .deps = &.{} },
};

test "directlyAffected matches srcs, widens deleted non-srcs to owner package, applies BUILD diffs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const changed = [_]ChangedFile{
        .{ .path = "libs/a/src/shared.zig", .kind = .modified, .owner_package = "libs/a" },
        .{ .path = "root.txt", .kind = .added, .owner_package = "" },
        .{ .path = "apps/y/README.md", .kind = .modified, .owner_package = "apps/y" },
        .{ .path = "libs/b/data.json", .kind = .deleted, .owner_package = "libs/b" },
        .{ .path = "notes.txt", .kind = .deleted },
        .{ .path = "apps/y/BUILD.kdl", .kind = .deleted, .owner_package = "apps/y" },
    };
    const direct = try directlyAffected(a, &sample_targets, &changed, &.{});
    try expectStrings(&.{ "//:root", "//libs/a:lib", "//libs/a:test", "//libs/b:lib" }, direct);

    try expectStrings(&.{"//libs/a:lib"}, try directlyAffected(a, &sample_targets, &.{.{ .path = "libs/a/src/a.zig", .kind = .deleted, .owner_package = "libs/a" }}, &.{}));

    const build_changes = [_]BuildFileChange{
        .{ .package = "apps/x", .diff = .{ .targets = &.{"bin"} } },
        .{ .package = "libs/a", .diff = .{ .targets = &.{} } },
        .{ .package = "apps/y", .diff = .all },
    };
    const via_build = try directlyAffected(a, &sample_targets, &.{}, &build_changes);
    try expectStrings(&.{ "//apps/x:bin", "//apps/y:bin" }, via_build);

    const checker = [_]IndexTarget{.{ .label = "//:conventions", .package = "", .srcs = &.{"apps/y/BUILD.kdl"}, .deps = &.{} }};
    const edited = [_]ChangedFile{.{ .path = "apps/y/BUILD.kdl", .kind = .modified, .owner_package = "apps/y" }};
    try expectStrings(&.{"//:conventions"}, try directlyAffected(a, &checker, &edited, &.{}));
}

test "directlyAffected matches a deleted file against srcs globs, honouring excludes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stacks_glob = [_]glob_match.Glob{.{ .patterns = &.{"stacks/*/*/*"}, .excludes = &.{"**/README.md"} }};
    const own_glob = [_]glob_match.Glob{.{ .patterns = &.{"src/**/*.ts"}, .excludes = &.{} }};
    const targets = [_]IndexTarget{
        .{ .label = "//:test-stacks", .package = "", .srcs = &.{"stacks/g/p/index.ts"}, .src_globs = &stacks_glob, .deps = &.{} },
        .{ .label = "//stacks/g/p:lib", .package = "stacks/g/p", .srcs = &.{"index.ts"}, .deps = &.{} },
        .{ .label = "//stacks/g/p:other", .package = "stacks/g/p", .srcs = &.{}, .deps = &.{} },
        .{ .label = "//libs/t:lib", .package = "libs/t", .srcs = &.{"src/a.ts"}, .src_globs = &own_glob, .deps = &.{} },
        .{ .label = "//libs/t:docs", .package = "libs/t", .srcs = &.{"docs.md"}, .deps = &.{} },
        .{ .label = "//libs/tx:lib", .package = "libs/tx", .srcs = &.{}, .src_globs = &own_glob, .deps = &.{} },
    };

    try expectStrings(
        &.{ "//:test-stacks", "//stacks/g/p:lib", "//stacks/g/p:other" },
        try directlyAffected(a, &targets, &.{.{ .path = "stacks/g/p/Pulumi.yaml", .kind = .deleted, .owner_package = "stacks/g/p" }}, &.{}),
    );
    try expectStrings(
        &.{"//:test-stacks"},
        try directlyAffected(a, &targets, &.{.{ .path = "stacks/g/q/main.ts", .kind = .deleted }}, &.{}),
    );
    try expectStrings(
        &.{ "//stacks/g/p:lib", "//stacks/g/p:other" },
        try directlyAffected(a, &targets, &.{.{ .path = "stacks/g/p/README.md", .kind = .deleted, .owner_package = "stacks/g/p" }}, &.{}),
    );
    try expectStrings(
        &.{},
        try directlyAffected(a, &targets, &.{.{ .path = "stacks/g/p/deep/x.ts", .kind = .deleted }}, &.{}),
    );
    try expectStrings(
        &.{ "//libs/t:docs", "//libs/t:lib" },
        try directlyAffected(a, &targets, &.{.{ .path = "libs/t/src/gone.ts", .kind = .deleted, .owner_package = "libs/t" }}, &.{}),
    );
    try expectStrings(
        &.{},
        try directlyAffected(a, &targets, &.{.{ .path = "stacks/g/q/main.ts", .kind = .modified }}, &.{}),
    );
    try expectStrings(
        &.{ "//:test-stacks", "//stacks/g/p:lib" },
        try directlyAffected(a, &targets, &.{
            .{ .path = "stacks/g/p/index.ts", .kind = .added, .owner_package = "stacks/g/p" },
            .{ .path = "stacks/g/q/old.ts", .kind = .deleted },
        }, &.{}),
    );
    try expectStrings(
        &.{"//:test-stacks"},
        try directlyAffected(a, &targets, &.{
            .{ .path = "stacks/g/q/old.ts", .kind = .deleted },
            .{ .path = "elsewhere/new.ts", .kind = .added },
        }, &.{}),
    );
}

test "affectedAmong follows multi-level reverse closure and leaves unrelated targets out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var all: [sample_targets.len][]const u8 = undefined;
    for (sample_targets, 0..) |t, i| all[i] = t.label;

    const result = try affectedAmong(a, &sample_targets, &.{"//libs/a:lib"}, &all);
    try expectStrings(&.{ "//apps/x:bin", "//libs/a:lib", "//libs/a:test", "//libs/b:lib" }, result);

    const leaf_only = try affectedAmong(a, &sample_targets, &.{"//apps/x:bin"}, &all);
    try expectStrings(&.{"//apps/x:bin"}, leaf_only);

    const subset = try affectedAmong(a, &sample_targets, &.{"//libs/a:lib"}, &.{ "//apps/y:bin", "//apps/x:bin", "//apps/x:bin" });
    try expectStrings(&.{"//apps/x:bin"}, subset);
}

test "affectedAmong handles diamond deps and tolerates cycles" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const diamond = [_]IndexTarget{
        .{ .label = "//:top", .package = "", .srcs = &.{}, .deps = &.{ "//:left", "//:right" } },
        .{ .label = "//:left", .package = "", .srcs = &.{}, .deps = &.{"//:base"} },
        .{ .label = "//:right", .package = "", .srcs = &.{}, .deps = &.{"//:base"} },
        .{ .label = "//:base", .package = "", .srcs = &.{}, .deps = &.{} },
        .{ .label = "//:other", .package = "", .srcs = &.{}, .deps = &.{} },
    };
    const all = [_][]const u8{ "//:top", "//:left", "//:right", "//:base", "//:other" };
    try expectStrings(
        &.{ "//:base", "//:left", "//:right", "//:top" },
        try affectedAmong(a, &diamond, &.{"//:base"}, &all),
    );
    try expectStrings(&.{ "//:right", "//:top" }, try affectedAmong(a, &diamond, &.{"//:right"}, &all));

    const cyclic = [_]IndexTarget{
        .{ .label = "//:p", .package = "", .srcs = &.{}, .deps = &.{"//:q"} },
        .{ .label = "//:q", .package = "", .srcs = &.{}, .deps = &.{ "//:p", "//:r" } },
        .{ .label = "//:r", .package = "", .srcs = &.{}, .deps = &.{} },
        .{ .label = "//:s", .package = "", .srcs = &.{}, .deps = &.{"//:p"} },
    };
    const cyc_all = [_][]const u8{ "//:p", "//:q", "//:r", "//:s" };
    try expectStrings(&.{ "//:p", "//:q", "//:r", "//:s" }, try affectedAmong(a, &cyclic, &.{"//:r"}, &cyc_all));

    const loop = [_]IndexTarget{
        .{ .label = "//:p", .package = "", .srcs = &.{}, .deps = &.{ "//:q", "//:r" } },
        .{ .label = "//:q", .package = "", .srcs = &.{}, .deps = &.{"//:p"} },
        .{ .label = "//:r", .package = "", .srcs = &.{}, .deps = &.{} },
    };
    try expectStrings(&.{ "//:p", "//:q", "//:r" }, try affectedAmong(a, &loop, &.{"//:r"}, &.{ "//:q", "//:p", "//:r" }));
}

const lock_base =
    \\{
    \\  "lockfileVersion": 1,
    \\  "workspaces": {
    \\    "": { "name": "root", "devDependencies": { "typescript": "^5", }, },
    \\    "apps/a": { "name": "a", "dependencies": { "@x/lib": "workspace:*", "left-pad": "^1", }, },
    \\    "apps/b": { "name": "b", "dependencies": { "chalk": "^5", }, },
    \\    "libs/lib": { "name": "@x/lib", "dependencies": { "ms": "^2", }, },
    \\  },
    \\  "packages": {
    \\    "@x/lib": ["@x/lib@workspace:libs/lib"],
    \\    "ansi": ["ansi@6.0.0", "", {}, "sha512-ansi6"],
    \\    "chalk": ["chalk@5.0.0", "", { "dependencies": { "ansi": "^6" } }, "sha512-chalk5"],
    \\    "chalk/ansi": ["ansi@5.0.0", "", {}, "sha512-ansi5"],
    \\    "left-pad": ["left-pad@1.3.0", "", {}, "sha512-leftpad"],
    \\    "ms": ["ms@2.1.3", "", {}, "sha512-ms2"],
    \\    "typescript": ["typescript@5.9.3", "", {}, "sha512-ts5"],
    \\  },
    \\}
;

fn lockVariant(a: Allocator, edits: []const [2][]const u8) ![]const u8 {
    var out: []const u8 = lock_base;
    for (edits) |e| {
        if (std.mem.find(u8, out, e[0]) == null) return error.TestEditNotFound;
        out = try std.mem.replaceOwned(u8, a, out, e[0], e[1]);
    }
    return out;
}

fn expectPackages(expected: []const []const u8, change: BunChange) !void {
    switch (change) {
        .global => |why| {
            std.debug.print("unexpected global change: {s}\n", .{why});
            return error.TestExpectedPackages;
        },
        .packages => |pkgs| try expectStrings(expected, pkgs),
    }
}

fn expectGlobal(needle: []const u8, change: BunChange) !void {
    switch (change) {
        .packages => return error.TestExpectedGlobal,
        .global => |why| if (std.mem.find(u8, why, needle) == null) {
            std.debug.print("reason \"{s}\" lacks \"{s}\"\n", .{ why, needle });
            return error.TestUnexpectedReason;
        },
    }
}

test "diffBunLockfile: a dependency added to one package changes that package only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const added = try lockVariant(a, &.{
        .{ "\"chalk\": \"^5\", }", "\"chalk\": \"^5\", \"zod\": \"^4\", }" },
        .{ "    \"typescript\": [", "    \"zod\": [\"zod@4.0.0\", \"\", {}, \"sha512-zod4\"],\n    \"typescript\": [" },
    });
    try expectPackages(&.{"apps/b"}, try diffBunLockfile(a, lock_base, added));
    try expectPackages(&.{}, try diffBunLockfile(a, lock_base, "\n\n" ++ lock_base ++ "\n"));
}

test "diffBunLockfile: a transitive re-pin changes exactly the packages whose closure reaches it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ansi = try lockVariant(a, &.{.{ "\"ansi@5.0.0\", \"\", {}, \"sha512-ansi5\"", "\"ansi@5.0.1\", \"\", {}, \"sha512-ansi51\"" }});
    try expectPackages(&.{"apps/b"}, try diffBunLockfile(a, lock_base, ansi));
    const ms = try lockVariant(a, &.{.{ "\"sha512-ms2\"", "\"sha512-ms2-other\"" }});
    try expectPackages(&.{ "apps/a", "libs/lib" }, try diffBunLockfile(a, lock_base, ms));
    const ts = try lockVariant(a, &.{.{ "typescript@5.9.3", "typescript@5.9.4" }});
    try expectPackages(&.{""}, try diffBunLockfile(a, lock_base, ts));
    const dep = try lockVariant(a, &.{.{ "\"ms@2.1.3\", \"\", {}", "\"ms@2.1.3\", \"\", { \"dependencies\": { \"ansi\": \"^6\" } }" }});
    try expectPackages(&.{ "apps/a", "libs/lib" }, try diffBunLockfile(a, lock_base, dep));
}

test "diffBunLockfile: a changed workspace changes the workspaces that depend on it, by name or by link" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lib_dep: [2][]const u8 = .{ "\"ms\": \"^2\", }, }", "\"ms\": \"^2\", \"left-pad\": \"^1\", }, }" };
    try expectPackages(&.{ "apps/a", "libs/lib" }, try diffBunLockfile(a, lock_base, try lockVariant(a, &.{lib_dep})));

    const no_link: [2][]const u8 = .{ "    \"@x/lib\": [\"@x/lib@workspace:libs/lib\"],\n", "" };
    try expectPackages(&.{ "apps/a", "libs/lib" }, try diffBunLockfile(a, try lockVariant(a, &.{no_link}), try lockVariant(a, &.{ no_link, lib_dep })));

    const renamed: [2][]const u8 = .{ "\"name\": \"@x/lib\"", "\"name\": \"@x/renamed\"" };
    try expectPackages(&.{ "apps/a", "libs/lib" }, try diffBunLockfile(a, try lockVariant(a, &.{renamed}), try lockVariant(a, &.{ renamed, lib_dep })));
}

test "diffBunLockfile: a dependency cycle between workspaces changes both or neither" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cycle: [2][]const u8 = .{ "\"ms\": \"^2\", }, }", "\"ms\": \"^2\", \"a\": \"workspace:*\", }, }" };
    const base = try lockVariant(a, &.{cycle});
    const ms = try lockVariant(a, &.{ cycle, .{ "\"sha512-ms2\"", "\"sha512-ms2-other\"" } });
    try expectPackages(&.{ "apps/a", "libs/lib" }, try diffBunLockfile(a, base, ms));
    const left_pad = try lockVariant(a, &.{ cycle, .{ "\"sha512-leftpad\"", "\"sha512-leftpad-other\"" } });
    try expectPackages(&.{ "apps/a", "libs/lib" }, try diffBunLockfile(a, base, left_pad));
    const ansi = try lockVariant(a, &.{ cycle, .{ "\"sha512-ansi5\"", "\"sha512-ansi5-other\"" } });
    try expectPackages(&.{"apps/b"}, try diffBunLockfile(a, base, ansi));
}

test "diffBunLockfile: changes it cannot attribute and lockfiles it cannot read are global" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const overrides = try lockVariant(a, &.{.{ "  \"packages\": {", "  \"overrides\": { \"ms\": \"2.0.0\" },\n  \"packages\": {" }});
    try expectGlobal("\"overrides\" changed", try diffBunLockfile(a, lock_base, overrides));
    const config = try lockVariant(a, &.{.{ "\"lockfileVersion\": 1,", "\"lockfileVersion\": 1, \"configVersion\": 1," }});
    try expectGlobal("\"configVersion\" changed", try diffBunLockfile(a, lock_base, config));
    try expectGlobal("unsupported lockfileVersion 9", try diffBunLockfile(a, lock_base, try lockVariant(a, &.{.{ "\"lockfileVersion\": 1", "\"lockfileVersion\": 9" }})));
    try expectGlobal("not valid JSON", try diffBunLockfile(a, lock_base, "{ \"lockfileVersion\": 1, "));
    try expectGlobal("missing \"workspaces\"", try diffBunLockfile(a, lock_base, "{ \"lockfileVersion\": 1, \"packages\": { \"ms\": [\"ms@2.1.3\", \"\", {}, \"sha512-x\"] } }"));
    try expectGlobal("base version", try diffBunLockfile(a, "<<<<<<< conflict", lock_base));
    try expectGlobal("new", try diffBunLockfile(a, null, lock_base));
    try expectGlobal("deleted", try diffBunLockfile(a, lock_base, null));
}

test "diffRootManifest attributes structural changes to the root package" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = "{ \"name\": \"root\", \"workspaces\": [\"apps/*\"] }";
    try expectPackages(&.{}, try diffRootManifest(a, old, "{\n  \"workspaces\": [\"apps/*\"],\n  \"name\": \"root\"\n}\n"));
    try expectPackages(&.{""}, try diffRootManifest(a, old, "{ \"name\": \"root\", \"workspaces\": [\"apps/*\", \"libs/*\"] }"));
    try expectGlobal("not valid JSON", try diffRootManifest(a, old, "{ \"name\": "));
    try expectGlobal("deleted", try diffRootManifest(a, old, null));
}

test "installedName takes the last, possibly scoped, component of a packages key" {
    try testing.expectEqualStrings("ms", installedName("ms"));
    try testing.expectEqualStrings("@s/a", installedName("@s/a"));
    try testing.expectEqualStrings("ansi", installedName("chalk/ansi"));
    try testing.expectEqualStrings("@t/a", installedName("@s/p/@t/a"));
    try testing.expectEqualStrings("a", installedName("@s/p/a"));
}

const bun_targets = [_]IndexTarget{
    .{ .label = "//:bun-workspace", .package = "", .srcs = &.{ "package.json", "bun.lock" }, .deps = &.{} },
    .{ .label = "//:test-scripts", .package = "", .srcs = &.{ "bun.lock", "scripts/x.test.ts" }, .deps = &.{} },
    .{ .label = "//apps/a:lib", .package = "apps/a", .srcs = &.{"index.ts"}, .deps = &.{"//libs/lib:lib"} },
    .{ .label = "//apps/a:test", .package = "apps/a", .srcs = &.{}, .deps = &.{ "//:bun-workspace", "//apps/a:lib" } },
    .{ .label = "//apps/b:test", .package = "apps/b", .srcs = &.{}, .deps = &.{"//:bun-workspace"} },
    .{ .label = "//apps/c:deploy", .package = "apps/c", .srcs = &.{"deploy.sh"}, .deps = &.{"//apps/a:test"} },
    .{ .label = "//libs/lib:lib", .package = "libs/lib", .srcs = &.{"lib.ts"}, .deps = &.{} },
    .{ .label = "//libs/lib:test", .package = "libs/lib", .srcs = &.{}, .deps = &.{ "//:bun-workspace", "//libs/lib:lib" } },
    .{ .label = "//libs/zig/k:test", .package = "libs/zig/k", .srcs = &.{"k.zig"}, .deps = &.{} },
    .{ .label = "//libs/roc/r:check", .package = "libs/roc/r", .srcs = &.{"r.roc"}, .deps = &.{} },
};

fn bunSelection(a: Allocator, packages: []const []const u8) ![]const []const u8 {
    var all: [bun_targets.len][]const u8 = undefined;
    for (bun_targets, 0..) |t, i| all[i] = t.label;
    const direct = try bunAffected(a, &bun_targets, "bun.lock", packages);
    return affectedAmong(a, &bun_targets, direct, &all);
}

test "bunAffected: a package's change affects its Bun targets and their dependents only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectStrings(&.{"//apps/b:test"}, try bunSelection(a, &.{"apps/b"}));
    try expectStrings(&.{ "//apps/a:test", "//apps/c:deploy", "//libs/lib:test" }, try bunSelection(a, &.{"libs/lib"}));
    try expectStrings(&.{}, try bunSelection(a, &.{}));
}

test "bunAffected: a root package change affects every Bun target and no Zig or Roc target" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectStrings(&.{
        "//:bun-workspace",
        "//:test-scripts",
        "//apps/a:test",
        "//apps/b:test",
        "//apps/c:deploy",
        "//libs/lib:test",
    }, try bunSelection(a, &.{""}));
    const sibling = [_]IndexTarget{
        .{ .label = "//:ws", .package = "", .srcs = &.{"bun.lock"}, .deps = &.{} },
        .{ .label = "//apps/bx:test", .package = "apps/bx", .srcs = &.{}, .deps = &.{"//:ws"} },
        .{ .label = "//apps/b/sub:test", .package = "apps/b/sub", .srcs = &.{}, .deps = &.{"//:ws"} },
    };
    try expectStrings(&.{"//apps/b/sub:test"}, try bunAffected(a, &sibling, "bun.lock", &.{"apps/b"}));
}

test "bunAffected: an AllPackagesInfo target is reached by every package's change" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const targets = [_]IndexTarget{
        .{ .label = "//:bun-workspace", .package = "", .srcs = &.{"bun.lock"}, .deps = &.{} },
        .{ .label = "//:install", .package = "", .srcs = &.{"bun.lock"}, .deps = &.{}, .all_packages = true },
        .{ .label = "//:check", .package = "", .srcs = &.{"bun.lock"}, .deps = &.{} },
        .{ .label = "//:release", .package = "", .srcs = &.{}, .deps = &.{"//:install"} },
        .{ .label = "//:docs", .package = "", .srcs = &.{"docs.md"}, .deps = &.{}, .all_packages = true },
        .{ .label = "//apps/a:test", .package = "apps/a", .srcs = &.{}, .deps = &.{"//:bun-workspace"} },
        .{ .label = "//apps/b:test", .package = "apps/b", .srcs = &.{}, .deps = &.{"//:bun-workspace"} },
    };
    try expectStrings(&.{ "//:install", "//:release", "//apps/b:test" }, try bunAffected(a, &targets, "bun.lock", &.{"apps/b"}));
    try expectStrings(&.{}, try bunAffected(a, &targets, "bun.lock", &.{}));
}

test "bun.lock trailing-comma stripping leaves commas inside strings alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out = try stripTrailingCommas(arena.allocator(), "{\"a\": \"x,}\", \"b\": [\"\\\",]\", 1, ], }");
    try std.testing.expectEqualStrings("{\"a\": \"x,}\", \"b\": [\"\\\",]\", 1 ] }", out);
}

fn mod(path: []const u8) ChangedFile {
    return .{ .path = path, .kind = .modified };
}

const go_targets = [_]IndexTarget{
    .{ .label = "//:go-mod", .package = "", .srcs = &.{ "go.mod", "go.sum" }, .deps = &.{} },
    .{ .label = "//:go-download", .package = "", .srcs = &.{ "go.mod", "go.sum" }, .deps = &.{}, .all_packages = true },
    .{ .label = "//apps/api:test", .package = "apps/api", .srcs = &.{"main_test.go"}, .deps = &.{ "//:go-mod", "//libs/go/db:lib" }, .rule = "go_test" },
    .{ .label = "//apps/worker:test", .package = "apps/worker", .srcs = &.{"main_test.go"}, .deps = &.{"//:go-mod"}, .rule = "go_test" },
    .{ .label = "//apps/worker:deploy", .package = "apps/worker", .srcs = &.{"deploy.sh"}, .deps = &.{"//apps/worker:test"} },
    .{ .label = "//libs/go/db:lib", .package = "libs/go/db", .srcs = &.{"db.go"}, .deps = &.{} },
    .{ .label = "//mods/a:test", .package = "mods/a", .srcs = &.{ "go.mod", "go.sum", "a_test.go" }, .deps = &.{} },
    .{ .label = "//mods/b:test", .package = "mods/b", .srcs = &.{ "go.mod", "go.sum", "b_test.go" }, .deps = &.{} },
    .{ .label = "//web:test", .package = "web", .srcs = &.{"x.test.ts"}, .deps = &.{} },
};

test "pluginAffected: a package's dependency change affects the readers at or below it and their dependents only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectStrings(&.{ "//:go-download", "//apps/worker:deploy", "//apps/worker:test" }, try pluginAffected(a, &go_targets, &.{mod("go.sum")}, &.{"apps/worker"}, &.{}));
    try expectStrings(&.{ "//:go-download", "//:go-mod", "//apps/api:test", "//apps/worker:deploy", "//apps/worker:test" }, try pluginAffected(a, &go_targets, &.{mod("go.sum")}, &.{""}, &.{}));
    try expectStrings(&.{ "//:go-download", "//apps/api:test" }, try pluginAffected(a, &go_targets, &.{mod("go.sum")}, &.{"libs/go/db"}, &.{}));
    try expectStrings(&.{ "//:go-download", "//:go-mod", "//apps/api:test", "//apps/worker:deploy", "//apps/worker:test" }, try pluginAffected(a, &go_targets, &.{mod("go.sum")}, &.{}, &.{"//:go-mod"}));
    try expectStrings(&.{}, try pluginAffected(a, &go_targets, &.{mod("go.sum")}, &.{}, &.{}));
    try expectStrings(&.{"//:go-download"}, try pluginAffected(a, &go_targets, &.{mod("go.sum")}, &.{"web"}, &.{"//web:test"}));
}

test "pluginAffected: with several lockfiles only the readers of a changed one count" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectStrings(&.{"//mods/a:test"}, try pluginAffected(a, &go_targets, &.{mod("mods/a/go.sum")}, &.{ "mods/a", "mods/b" }, &.{}));
    try expectStrings(&.{ "//mods/a:test", "//mods/b:test" }, try pluginAffected(a, &go_targets, &.{ mod("mods/a/go.sum"), mod("mods/b/go.mod") }, &.{""}, &.{}));
}

test "readersOf lists, by label, every target that reads an input directly or through its deps, and which inputs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const readers = try readersOf(a, &go_targets, &.{ mod("go.sum"), mod("mods/b/go.mod") });
    var labels: std.ArrayList([]const u8) = .empty;
    for (readers) |r| try labels.append(a, go_targets[r.target].label);
    try expectStrings(&.{ "//:go-download", "//:go-mod", "//apps/api:test", "//apps/worker:deploy", "//apps/worker:test", "//mods/b:test" }, labels.items);
    try expectStrings(&.{"go.sum"}, readers[3].reads);
    try expectStrings(&.{"mods/b/go.mod"}, readers[5].reads);
    try testing.expectEqual(@as(usize, 0), (try readersOf(a, &go_targets, &.{mod("other.lock")})).len);
}

test "pluginAffected and readersOf count a deleted claimed file the way an ordinary deletion counts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lock_glob = [_]glob_match.Glob{.{ .patterns = &.{"*.lock"}, .excludes = &.{} }};
    const targets = [_]IndexTarget{
        .{ .label = "//mods/a:test", .package = "mods/a", .srcs = &.{"a_test.go"}, .src_globs = &lock_glob, .deps = &.{} },
        .{ .label = "//mods/b:test", .package = "mods/b", .srcs = &.{"b_test.go"}, .deps = &.{} },
        .{ .label = "//mods/c:test", .package = "mods/c", .srcs = &.{"c_test.go"}, .deps = &.{"//mods/b:test"} },
    };
    const deleted = [_]ChangedFile{
        .{ .path = "mods/a/deps.lock", .kind = .deleted, .owner_package = "mods/a" },
        .{ .path = "mods/b/deps.lock", .kind = .deleted, .owner_package = "mods/b" },
    };
    const readers = try readersOf(a, &targets, &deleted);
    try testing.expectEqual(@as(usize, 3), readers.len);
    try expectStrings(&.{"mods/a/deps.lock"}, readers[0].reads);
    try expectStrings(&.{"mods/b/deps.lock"}, readers[2].reads);
    try expectStrings(&.{ "//mods/a:test", "//mods/b:test", "//mods/c:test" }, try pluginAffected(a, &targets, &deleted, &.{""}, &.{}));
    try expectStrings(&.{"//mods/a:test"}, try pluginAffected(a, &targets, &deleted, &.{"mods/a"}, &.{}));
    try expectStrings(&.{}, try pluginAffected(a, &targets, &.{.{ .path = "mods/a/deps.lock", .kind = .modified }}, &.{"mods/a"}, &.{}));
}
