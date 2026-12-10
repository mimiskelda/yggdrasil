const std = @import("std");
const Allocator = std.mem.Allocator;
const sdk = @import("sindri_plugin");
const json = sdk.reply.json;
const bun_lock = @import("bun_lock.zig");

pub const protocol_version = 2;

pub const lockfile_name = "bun.lock";
pub const manifest_name = "package.json";

pub const Change = union(enum) {
    packages: []const []const u8,
    global: []const u8,
};

pub const Changed = struct {
    path: []const u8,
    kind: []const u8 = "",
};

pub const FileEntry = struct {
    path: []const u8,
    kind: []const u8 = "",
    base: ?[]const u8 = null,
    head: ?[]const u8 = null,
};

pub const Candidate = struct {
    label: []const u8,
    package: []const u8 = "",
    reads: []const []const u8 = &.{},
};

const Request = struct {
    protocol: i64,
    request: []const u8,
    round: i64 = 0,
    changed: []const Changed = &.{},
    files: []const FileEntry = &.{},
    targets: []const Candidate = &.{},
};

pub const Affected = struct {
    packages: []const []const u8,
    targets: []const []const u8,
};

pub const Decision = union(enum) {
    global: []const u8,
    affected: Affected,
};

pub fn respond(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    const request = std.json.parseFromSliceLeaky(Request, a, input, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return json(a, .{ .protocol = protocol_version, .@"error" = "malformed affected request" }),
    };
    if (request.protocol != protocol_version) return json(a, .{ .protocol = protocol_version, .@"error" = "unsupported affected protocol" });
    const changed = try a.alloc([]const u8, request.changed.len);
    for (request.changed, changed) |c, *out| out.* = c.path;
    if (std.mem.eql(u8, request.request, "files")) return json(a, .{ .protocol = protocol_version, .files = try fileGlobs(a, changed) });
    if (!std.mem.eql(u8, request.request, "affected")) return json(a, .{ .protocol = protocol_version, .@"error" = "unknown affected request" });
    if (request.round != 0) return json(a, .{ .protocol = protocol_version, .@"error" = "this plugin reads no store, so it takes 1 round" });
    return switch (try decide(a, changed, request.files, request.targets)) {
        .global => |reason| json(a, .{ .protocol = protocol_version, .global = reason }),
        .affected => |r| json(a, .{ .protocol = protocol_version, .packages = r.packages, .targets = r.targets }),
    };
}

pub fn fileGlobs(a: Allocator, changed: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (changed) |p| {
        if (!std.mem.eql(u8, basename(p), manifest_name)) continue;
        try out.append(a, try join(a, dirname(p), lockfile_name));
    }
    return sortedUnique(a, out.items);
}

pub fn decide(a: Allocator, changed: []const []const u8, files: []const FileEntry, targets: []const Candidate) Allocator.Error!Decision {
    var packages: std.ArrayList([]const u8) = .empty;
    var labels: std.ArrayList([]const u8) = .empty;
    for (changed) |p| {
        const dir = dirname(p);
        const name = basename(p);
        if (std.mem.eql(u8, name, lockfile_name) or (std.mem.eql(u8, name, manifest_name) and find(files, try join(a, dir, lockfile_name)) != null)) {
            const entry = find(files, p) orelse
                return .{ .global = try std.fmt.allocPrint(a, "{s}: Sindri sent no contents", .{p}) };
            const change = if (std.mem.eql(u8, name, lockfile_name))
                try diffLockfile(a, entry.base, entry.head)
            else
                try diffRootManifest(a, entry.base, entry.head);
            switch (change) {
                .global => |why| return .{ .global = try std.fmt.allocPrint(a, "{s}: {s}", .{ p, why }) },
                .packages => |pkgs| for (pkgs) |pkg| {
                    const full = try joinNormalized(a, dir, pkg) orelse
                        return .{ .global = try std.fmt.allocPrint(a, "{s}: workspace \"{s}\" is outside the workspace", .{ p, pkg }) };
                    try packages.append(a, full);
                },
            }
            continue;
        }
        for (targets) |t| {
            if (reads(t, p)) try labels.append(a, t.label);
        }
    }
    return .{ .affected = .{ .packages = try sortedUnique(a, packages.items), .targets = try sortedUnique(a, labels.items) } };
}

pub fn diffLockfile(a: Allocator, old_source: ?[]const u8, new_source: ?[]const u8) Allocator.Error!Change {
    const old_src = old_source orelse return .{ .global = "the lockfile is new" };
    const new_src = new_source orelse return .{ .global = "the lockfile was deleted" };
    var reason: []const u8 = "";
    const base = bun_lock.parseGraph(a, old_src, &reason) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .global = try std.fmt.allocPrint(a, "cannot read the base version: {s}", .{reason}) },
    };
    const head = bun_lock.parseGraph(a, new_src, &reason) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .global = try std.fmt.allocPrint(a, "cannot read it: {s}", .{reason}) },
    };

    for (head.top.keys(), head.top.values()) |key, fp| {
        const old_fp = base.top.get(key);
        if (old_fp == null or old_fp.? != fp) return .{ .global = try std.fmt.allocPrint(a, "\"{s}\" changed", .{key}) };
    }
    for (base.top.keys()) |key| {
        if (!head.top.contains(key)) return .{ .global = try std.fmt.allocPrint(a, "\"{s}\" changed", .{key}) };
    }

    var changed_names: std.StringHashMapUnmanaged(void) = .empty;
    var bit = base.names.iterator();
    while (bit.next()) |e| {
        const other = head.names.get(e.key_ptr.*);
        if (other == null or other.?.fingerprint != e.value_ptr.fingerprint) try changed_names.put(a, e.key_ptr.*, {});
    }
    var hit = head.names.iterator();
    while (hit.next()) |e| {
        if (!base.names.contains(e.key_ptr.*)) try changed_names.put(a, e.key_ptr.*, {});
    }

    var changed_workspaces: std.StringHashMapUnmanaged(void) = .empty;
    for (base.workspaces.keys(), base.workspaces.values()) |path, ws| {
        const other = head.workspaces.get(path);
        if (other == null or other.?.fingerprint != ws.fingerprint) try changed_workspaces.put(a, path, {});
    }
    for (head.workspaces.keys()) |path| {
        if (!base.workspaces.contains(path)) try changed_workspaces.put(a, path, {});
    }

    const base_reach = try workspacesReachingChange(a, &base, &changed_names, &changed_workspaces);
    const head_reach = try workspacesReachingChange(a, &head, &changed_names, &changed_workspaces);

    var out: std.ArrayList([]const u8) = .empty;
    for ([_]*const bun_lock.Graph{ &base, &head }, 0..) |side, si| {
        for (side.workspaces.keys()) |path| {
            if (si == 1 and base.workspaces.contains(path)) continue;
            if (base_reach.contains(path) or head_reach.contains(path)) try out.append(a, path);
        }
    }
    std.mem.sort([]const u8, out.items, {}, lessThan);
    return .{ .packages = out.items };
}

pub fn diffRootManifest(a: Allocator, old_source: ?[]const u8, new_source: ?[]const u8) Allocator.Error!Change {
    const old_src = old_source orelse return .{ .global = "the root manifest is new" };
    const new_src = new_source orelse return .{ .global = "the root manifest was deleted" };
    const old_v = std.json.parseFromSliceLeaky(std.json.Value, a, old_src, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .global = "the base version is not valid JSON" },
    };
    const new_v = std.json.parseFromSliceLeaky(std.json.Value, a, new_src, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .global = "it is not valid JSON" },
    };
    if (bun_lock.jsonFingerprint(old_v) == bun_lock.jsonFingerprint(new_v)) return .{ .packages = &.{} };
    return .{ .packages = try a.dupe([]const u8, &.{""}) };
}

const Node = struct { is_path: bool, key: []const u8 };

const Edges = std.StringHashMapUnmanaged(std.ArrayList(Node));

fn addEdge(a: Allocator, into: *Edges, to: []const u8, from: Node) Allocator.Error!void {
    const gop = try into.getOrPut(a, to);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    try gop.value_ptr.append(a, from);
}

fn visit(a: Allocator, node: Node, seen_names: *std.StringHashMapUnmanaged(void), seen_paths: *std.StringHashMapUnmanaged(void), queue: *std.ArrayList(Node)) Allocator.Error!void {
    const seen = if (node.is_path) seen_paths else seen_names;
    if ((try seen.getOrPut(a, node.key)).found_existing) return;
    try queue.append(a, node);
}

fn workspacesReachingChange(
    a: Allocator,
    graph: *const bun_lock.Graph,
    changed_names: *const std.StringHashMapUnmanaged(void),
    changed_workspaces: *const std.StringHashMapUnmanaged(void),
) Allocator.Error!std.StringHashMapUnmanaged(void) {
    var into_name: Edges = .empty;
    var into_path: Edges = .empty;
    for (graph.workspaces.keys(), graph.workspaces.values()) |path, ws| {
        for (ws.deps.items) |d| try addEdge(a, &into_name, d, .{ .is_path = true, .key = path });
    }
    var wit = graph.workspace_by_name.iterator();
    while (wit.next()) |e| try addEdge(a, &into_path, e.value_ptr.*, .{ .is_path = false, .key = e.key_ptr.* });
    var nit = graph.names.iterator();
    while (nit.next()) |e| {
        const from: Node = .{ .is_path = false, .key = e.key_ptr.* };
        for (e.value_ptr.deps.items) |d| try addEdge(a, &into_name, d, from);
        for (e.value_ptr.links.items) |path| try addEdge(a, &into_path, path, from);
    }

    var seen_names: std.StringHashMapUnmanaged(void) = .empty;
    var seen_paths: std.StringHashMapUnmanaged(void) = .empty;
    var queue: std.ArrayList(Node) = .empty;
    var cit = changed_names.keyIterator();
    while (cit.next()) |k| try visit(a, .{ .is_path = false, .key = k.* }, &seen_names, &seen_paths, &queue);
    var pit = changed_workspaces.keyIterator();
    while (pit.next()) |k| try visit(a, .{ .is_path = true, .key = k.* }, &seen_names, &seen_paths, &queue);
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const node = queue.items[head];
        const into = if (node.is_path) &into_path else &into_name;
        const sources = into.get(node.key) orelse continue;
        for (sources.items) |from| try visit(a, from, &seen_names, &seen_paths, &queue);
    }
    return seen_paths;
}

fn reads(t: Candidate, path: []const u8) bool {
    for (t.reads) |r| if (std.mem.eql(u8, r, path)) return true;
    return false;
}

fn find(files: []const FileEntry, path: []const u8) ?FileEntry {
    for (files) |f| if (std.mem.eql(u8, f.path, path)) return f;
    return null;
}

pub fn joinNormalized(a: Allocator, dir: []const u8, rel: []const u8) Allocator.Error!?[]const u8 {
    if (rel.len > 0 and rel[0] == '/') return null;
    if (std.mem.findScalar(u8, rel, '\\') != null) return null;
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, dir, '/');
    while (it.next()) |p| if (p.len > 0) try parts.append(a, p);
    it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..")) {
            if (parts.pop() == null) return null;
        } else try parts.append(a, p);
    }
    return try std.mem.join(a, "/", parts.items);
}

fn join(a: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (dir.len == 0) return name;
    return std.mem.concat(a, u8, &.{ dir, "/", name });
}

fn dirname(path: []const u8) []const u8 {
    return if (std.mem.findScalarLast(u8, path, '/')) |s| path[0..s] else "";
}

fn basename(path: []const u8) []const u8 {
    return if (std.mem.findScalarLast(u8, path, '/')) |s| path[s + 1 ..] else path;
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
