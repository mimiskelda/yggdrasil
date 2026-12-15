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

pub const FileListing = struct {
    head: []const []const u8,
    untracked: []const ChangedFile,
};

pub fn parseTaggedFilesZ(allocator: Allocator, out: []const u8) (GitOutputError || Allocator.Error)!FileListing {
    var deleted: std.StringHashMapUnmanaged(void) = .empty;
    defer deleted.deinit(allocator);
    var it = std.mem.splitScalar(u8, out, 0);
    while (it.next()) |entry| {
        if (entry.len == 0) continue;
        if (entry.len < 3 or entry[1] != ' ') return error.InvalidGitOutput;
        if (entry[0] == 'R') try deleted.put(allocator, entry[2..], {});
    }
    var head: std.ArrayList([]const u8) = .empty;
    errdefer head.deinit(allocator);
    var untracked: std.ArrayList(ChangedFile) = .empty;
    errdefer untracked.deinit(allocator);
    it.reset();
    while (it.next()) |entry| {
        if (entry.len == 0 or entry[0] == 'R') continue;
        const path = entry[2..];
        if (entry[0] == '?') try untracked.append(allocator, .{ .path = path, .kind = .added });
        if (!deleted.contains(path)) try head.append(allocator, path);
    }
    return .{ .head = try head.toOwnedSlice(allocator), .untracked = try untracked.toOwnedSlice(allocator) };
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

const Fingerprints = struct {
    nodes: []u64,
    plugins: []PluginPin,
};

const PluginPin = struct {
    name: []const u8,
    pin: u64,
};

fn workspaceFingerprints(allocator: Allocator, doc: kdl.Document) Allocator.Error!Fingerprints {
    var nodes: std.ArrayList(u64) = .empty;
    errdefer nodes.deinit(allocator);
    var plugins: std.ArrayList(PluginPin) = .empty;
    errdefer plugins.deinit(allocator);
    for (doc.nodes) |node| {
        if (std.mem.eql(u8, node.name, "tags")) continue;
        if (std.mem.eql(u8, node.name, "plugin")) {
            var module = node;
            module.children = &.{};
            const name = if (node.args.len > 0) node.args[0].asString() orelse "" else "";
            try plugins.append(allocator, .{ .name = name, .pin = try fingerprintNode(allocator, module, .none) });
            continue;
        }
        try nodes.append(allocator, try fingerprintNode(allocator, node, .none));
    }
    return .{ .nodes = try nodes.toOwnedSlice(allocator), .plugins = try plugins.toOwnedSlice(allocator) };
}

fn pluginPinChanged(old: []const PluginPin, new: []const PluginPin) bool {
    for (old) |o| {
        for (new) |n| {
            if (std.mem.eql(u8, o.name, n.name)) {
                if (o.pin != n.pin) return true;
                break;
            }
        } else return true;
    }
    return false;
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
    defer allocator.free(a.nodes);
    defer allocator.free(a.plugins);
    const b = try workspaceFingerprints(allocator, new_doc);
    defer allocator.free(b.nodes);
    defer allocator.free(b.plugins);
    return !std.mem.eql(u64, a.nodes, b.nodes) or pluginPinChanged(a.plugins, b.plugins);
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

fn isAtOrBelow(pkg: []const u8, dir: []const u8) bool {
    if (dir.len == 0) return true;
    if (!std.mem.startsWith(u8, pkg, dir)) return false;
    return pkg.len == dir.len or pkg[dir.len] == '/';
}

fn listsSrc(t: IndexTarget, path: []const u8) bool {
    for (t.srcs) |src| if (query_graph.isPackageSrc(path, t.package, src)) return true;
    return false;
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

test "parseTaggedFilesZ lists the working tree's files without deleted ones, and the untracked ones as added" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const listing = try parseTaggedFilesZ(a, "? new file.txt\x00H a.txt\x00H gone\x00S sparse\x00H dir/b c.zig\x00R gone\x00");
    try testing.expectEqual(@as(usize, 4), listing.head.len);
    try testing.expectEqualStrings("new file.txt", listing.head[0]);
    try testing.expectEqualStrings("a.txt", listing.head[1]);
    try testing.expectEqualStrings("sparse", listing.head[2]);
    try testing.expectEqualStrings("dir/b c.zig", listing.head[3]);
    try testing.expectEqual(@as(usize, 1), listing.untracked.len);
    try testing.expectEqualStrings("new file.txt", listing.untracked[0].path);
    try testing.expectEqual(ChangeKind.added, listing.untracked[0].kind);
    const empty = try parseTaggedFilesZ(a, "");
    try testing.expectEqual(@as(usize, 0), empty.head.len + empty.untracked.len);
    try testing.expectError(error.InvalidGitOutput, parseTaggedFilesZ(a, "Hx\x00"));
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
    try testing.expect(try workspaceChangedIgnoringTags(a, synced, resynced));
    try testing.expect(try workspaceChangedIgnoringTags(a, old, bumped));
    try testing.expect(try workspaceChangedIgnoringTags(a, null, old));
    try testing.expect(try workspaceChangedIgnoringTags(a, old, "workspace {"));
}

test "workspaceChangedIgnoringTags counts a plugin's module changing or the plugin going, since a target-defined store keys on it, but not its children or a new plugin" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plugin =
        \\plugin "tf" url="https://e.invalid/tf-{s}.wasm" sha256="{s}" {{
        \\    sync {{ include "{s}"; }}
        \\    affected "{s}"
        \\}}
        \\
    ;
    const one = "1111111111111111111111111111111111111111111111111111111111111111";
    const old = try std.fmt.allocPrint(a, plugin, .{ "1", one, "infra/**", "**/.terraform.lock.hcl" });
    const rescoped = try std.fmt.allocPrint(a, plugin, .{ "1", one, "apps/**", "infra/.terraform.lock.hcl" });
    const repinned = try std.fmt.allocPrint(a, plugin, .{ "2", "2222222222222222222222222222222222222222222222222222222222222222", "infra/**", "**/.terraform.lock.hcl" });
    const added = try std.fmt.allocPrint(a, "{s}plugin \"go\" wasm=\"//tools:go\"\n", .{old});
    const relabelled = try std.fmt.allocPrint(a, "{s}plugin \"go\" wasm=\"//tools:go2\"\n", .{old});
    try testing.expect(!try workspaceChangedIgnoringTags(a, old, rescoped));
    try testing.expect(try workspaceChangedIgnoringTags(a, old, repinned));
    try testing.expect(try workspaceChangedIgnoringTags(a, null, old));
    try testing.expect(!try workspaceChangedIgnoringTags(a, old, added));
    try testing.expect(try workspaceChangedIgnoringTags(a, added, old));
    try testing.expect(try workspaceChangedIgnoringTags(a, added, relabelled));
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

test "pluginAffected: a package covers the packages below it but not a sibling sharing its prefix" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const targets = [_]IndexTarget{
        .{ .label = "//:ws", .package = "", .srcs = &.{"deps.lock"}, .deps = &.{} },
        .{ .label = "//apps/bx:test", .package = "apps/bx", .srcs = &.{}, .deps = &.{"//:ws"} },
        .{ .label = "//apps/b/sub:test", .package = "apps/b/sub", .srcs = &.{}, .deps = &.{"//:ws"} },
    };
    try expectStrings(&.{"//apps/b/sub:test"}, try pluginAffected(a, &targets, &.{mod("deps.lock")}, &.{"apps/b"}, &.{}));
}

test "pluginAffected: an AllPackagesInfo target counts only when it reads the changed input" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const targets = [_]IndexTarget{
        .{ .label = "//:ws", .package = "", .srcs = &.{"deps.lock"}, .deps = &.{} },
        .{ .label = "//:install", .package = "", .srcs = &.{"deps.lock"}, .deps = &.{}, .all_packages = true },
        .{ .label = "//:release", .package = "", .srcs = &.{}, .deps = &.{"//:install"} },
        .{ .label = "//:docs", .package = "", .srcs = &.{"docs.md"}, .deps = &.{}, .all_packages = true },
        .{ .label = "//apps/a:test", .package = "apps/a", .srcs = &.{}, .deps = &.{"//:ws"} },
        .{ .label = "//apps/b:test", .package = "apps/b", .srcs = &.{}, .deps = &.{"//:ws"} },
    };
    try expectStrings(&.{ "//:install", "//:release", "//apps/b:test" }, try pluginAffected(a, &targets, &.{mod("deps.lock")}, &.{"apps/b"}, &.{}));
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
