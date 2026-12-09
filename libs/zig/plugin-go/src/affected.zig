const std = @import("std");
const Allocator = std.mem.Allocator;
const go_mod = @import("go_mod.zig");
const go_work = @import("go_work.zig");
const go_sum = @import("go_sum.zig");
const deps_map = @import("deps_map.zig");
const path = @import("path.zig");

pub const protocol_version = 1;

pub const file_globs = [_][]const u8{ "**/" ++ deps_map.name, "**/go.mod", "**/go.sum", "**/go.work", "**/go.work.sum" };

const go_rules = [_][]const u8{ "go_library", "go_binary", "go_test", "go_vet" };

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
    rule: []const u8 = "",
    reads: []const []const u8 = &.{},
};

const Request = struct {
    protocol: i64,
    request: []const u8,
    changed: []const Changed = &.{},
    files: []const FileEntry = &.{},
    targets: []const Candidate = &.{},
};

pub const Decision = union(enum) {
    global: []const u8,
    targets: []const []const u8,
};

pub const Error = error{OutOfMemory};

pub fn respond(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    const request = std.json.parseFromSliceLeaky(Request, a, input, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return json(a, .{ .protocol = protocol_version, .@"error" = "malformed affected request" }),
    };
    if (request.protocol != protocol_version) return json(a, .{ .protocol = protocol_version, .@"error" = "unsupported affected protocol" });
    if (std.mem.eql(u8, request.request, "files")) return json(a, .{ .protocol = protocol_version, .files = file_globs });
    if (!std.mem.eql(u8, request.request, "affected")) return json(a, .{ .protocol = protocol_version, .@"error" = "unknown affected request" });
    const changed = try a.alloc([]const u8, request.changed.len);
    for (request.changed, changed) |c, *p| p.* = c.path;
    return switch (try decide(a, changed, request.files, request.targets)) {
        .global => |reason| json(a, .{ .protocol = protocol_version, .global = reason }),
        .targets => |labels| json(a, .{ .protocol = protocol_version, .targets = labels }),
    };
}

fn json(a: Allocator, value: anytype) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    jws.write(value) catch return error.OutOfMemory;
    return out.written();
}

const SumTable = std.StringHashMapUnmanaged(std.ArrayList([]const u8));

const Side = struct {
    files: *const deps_map.FileMap,
    map: ?deps_map.Map = null,
    root: ?deps_map.Root = null,
    invalid: ?[]const u8 = null,
    sums: SumTable = .empty,
};

const MapRoot = struct {
    dir: []const u8,
    map_path: []const u8,
    sides: [2]Side,
    covered: std.StringHashMapUnmanaged(void) = .empty,
};

pub fn decide(a: Allocator, changed: []const []const u8, files: []const FileEntry, targets: []const Candidate) Error!Decision {
    var base: deps_map.FileMap = .empty;
    var head: deps_map.FileMap = .empty;
    for (files) |f| {
        if (std.mem.eql(u8, f.kind, "unchanged")) {
            if (f.head) |h| {
                try base.put(a, f.path, h);
                try head.put(a, f.path, h);
            }
            continue;
        }
        if (f.base) |b| try base.put(a, f.path, b);
        if (f.head) |h| try head.put(a, f.path, h);
    }

    var roots: std.ArrayList(*MapRoot) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (files) |f| {
        if (!std.mem.eql(u8, path.basename(f.path), deps_map.name)) continue;
        const dir = path.dirname(f.path);
        if (path.ignoredDir(dir) or seen.contains(dir)) continue;
        try seen.put(a, dir, {});
        const mr = try a.create(MapRoot);
        mr.* = .{ .dir = dir, .map_path = f.path, .sides = .{ .{ .files = &base }, .{ .files = &head } } };
        for (&mr.sides) |*s| try load(a, mr, s);
        try roots.append(a, mr);
    }

    var uncovered: std.StringHashMapUnmanaged(void) = .empty;
    for (changed) |c| {
        var covered = false;
        for (roots.items) |mr| {
            if (!mr.covered.contains(c)) continue;
            covered = true;
            for (mr.sides, [_][]const u8{ "base", "head" }) |s, side_name| {
                if (s.invalid) |why| return .{ .global = try std.fmt.allocPrint(a, "{s} at {s}: {s}", .{ mr.map_path, side_name, why }) };
            }
        }
        if (!covered) try uncovered.put(a, c, {});
    }

    var named: std.ArrayList([]const u8) = .empty;
    for (targets) |t| {
        if (std.mem.eql(u8, t.rule, "go_workspace")) continue;
        if (try isNamed(a, t, roots.items, &uncovered)) try named.append(a, t.label);
    }
    return .{ .targets = try path.sortedUnique(a, named.items) };
}

fn isNamed(a: Allocator, t: Candidate, roots: []const *MapRoot, uncovered: *const std.StringHashMapUnmanaged(void)) Error!bool {
    for (go_rules) |r| {
        if (std.mem.eql(u8, t.rule, r)) break;
    } else return true;
    for (t.reads) |r| {
        if (uncovered.contains(r)) return true;
    }
    for (roots) |mr| {
        const reads_it = for (t.reads) |r| {
            if (mr.covered.contains(r)) break true;
        } else false;
        if (!reads_it) continue;
        if (try affectsTarget(a, mr, t)) return true;
    }
    return false;
}

fn affectsTarget(a: Allocator, mr: *const MapRoot, t: Candidate) Error!bool {
    const base = &mr.sides[0];
    const head = &mr.sides[1];
    const rel = path.under(mr.dir, t.package) orelse return true;
    const key = if (rel.len == 0) "." else rel;
    const test_kind = std.mem.eql(u8, t.rule, "go_test") or std.mem.eql(u8, t.rule, "go_vet");
    const b = base.map.?.packages.get(key) orelse return true;
    const h = head.map.?.packages.get(key) orelse return true;
    const bset = if (test_kind) b.@"test" else b.build;
    const hset = if (test_kind) h.@"test" else h.build;
    if (!path.eqlList(bset, hset)) return true;
    for (hset) |entry| {
        for (try entryModules(a, entry)) |m| {
            if (!sameLines(base.sums.get(m), head.sums.get(m))) return true;
        }
        if (localReplaceDir(entry)) |d| {
            const local_rel = if (std.mem.eql(u8, d, ".")) "" else d;
            const local_mod = try path.join(a, try path.join(a, mr.dir, local_rel), "go.mod");
            const base_local = try modFingerprint(a, base.files, local_mod) orelse return true;
            const head_local = try modFingerprint(a, head.files, local_mod) orelse return true;
            if (!std.mem.eql(u8, base_local, head_local)) return true;
        }
    }
    const module_dir = nearest(head.root.?.modules, t.package) orelse return true;
    const base_module_dir = nearest(base.root.?.modules, t.package) orelse return true;
    if (!std.mem.eql(u8, module_dir, base_module_dir)) return true;
    const mod_path = try path.join(a, module_dir, "go.mod");
    const base_fp = try modFingerprint(a, base.files, mod_path) orelse return true;
    const head_fp = try modFingerprint(a, head.files, mod_path) orelse return true;
    if (!std.mem.eql(u8, base_fp, head_fp)) return true;
    if (head.root.?.work or base.root.?.work) {
        const work_path = try path.join(a, mr.dir, "go.work");
        const bw = try workFingerprint(a, base.files, work_path) orelse return true;
        const hw = try workFingerprint(a, head.files, work_path) orelse return true;
        if (!std.mem.eql(u8, bw, hw)) return true;
    }
    return false;
}

fn sameLines(x: ?std.ArrayList([]const u8), y: ?std.ArrayList([]const u8)) bool {
    const xs = if (x) |l| l.items else &.{};
    const ys = if (y) |l| l.items else &.{};
    return path.eqlList(xs, ys);
}

fn nearest(modules: []const []const u8, package: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    for (modules) |m| {
        if (path.under(m, package) == null) continue;
        if (best == null or m.len > best.?.len) best = m;
    }
    return best;
}

fn modFingerprint(a: Allocator, files: *const deps_map.FileMap, mod_path: []const u8) Allocator.Error!?[]const u8 {
    const contents = files.get(mod_path) orelse return null;
    var message: []const u8 = "";
    const mod = go_mod.parse(a, mod_path, contents, &message) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidInput => return null,
    };
    return mod.fingerprint;
}

fn workFingerprint(a: Allocator, files: *const deps_map.FileMap, work_path: []const u8) Allocator.Error!?[]const u8 {
    const contents = files.get(work_path) orelse return null;
    var message: []const u8 = "";
    const work = go_work.parse(a, work_path, contents, &message) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidInput => return null,
    };
    return work.fingerprint;
}

fn entryModules(a: Allocator, entry: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const old, const new = std.mem.cut(u8, entry, "=>") orelse .{ entry, "" };
    try out.append(a, try moduleKey(a, old));
    if (new.len > 0 and !std.mem.startsWith(u8, new, "dir:")) try out.append(a, try moduleKey(a, new));
    return out.items;
}

fn localReplaceDir(entry: []const u8) ?[]const u8 {
    _, const new = std.mem.cut(u8, entry, "=>") orelse return null;
    return std.mem.cutPrefix(u8, new, "dir:");
}

fn moduleKey(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    const at = std.mem.findScalarLast(u8, s, '@') orelse return s;
    return std.mem.concat(a, u8, &.{ s[0..at], " ", s[at + 1 ..] });
}

fn load(a: Allocator, mr: *MapRoot, s: *Side) Error!void {
    try mr.covered.put(a, mr.map_path, {});
    var message: []const u8 = "";
    const root = deps_map.root(a, s.files, mr.dir, &message) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidInput => null,
    };
    const root_why = message;
    if (root) |r| {
        s.root = r;
        for (r.inputs) |input| try mr.covered.put(a, try path.join(a, mr.dir, input), {});
    }
    const contents = s.files.get(mr.map_path) orelse {
        s.invalid = "the map does not exist";
        return;
    };
    message = "";
    const map = deps_map.parse(a, contents, &message) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidInput => {
            s.invalid = try std.fmt.allocPrint(a, "the map cannot be read: {s}", .{message});
            return;
        },
    };
    s.map = map;
    for (map.inputs) |input| try mr.covered.put(a, try path.join(a, mr.dir, input), {});
    const r = root orelse {
        s.invalid = try std.fmt.allocPrint(a, "its lock inputs cannot be computed: {s}", .{root_why});
        return;
    };
    if (!path.eqlList(map.inputs, r.inputs)) {
        s.invalid = try std.fmt.allocPrint(a, "its inputs are not the lock inputs {s}; regenerate it", .{try std.mem.join(a, ", ", r.inputs)});
        return;
    }
    const computed = try deps_map.digest(a, s.files, mr.dir, r.inputs) orelse {
        s.invalid = "a lock input is missing";
        return;
    };
    if (!std.mem.eql(u8, &computed, map.digest)) {
        s.invalid = "it is stale: its digest does not match its inputs; regenerate it";
        return;
    }
    for (r.inputs) |input| {
        const base = path.basename(input);
        if (!std.mem.eql(u8, base, "go.sum") and !std.mem.eql(u8, base, "go.work.sum")) continue;
        const file = try path.join(a, mr.dir, input);
        message = "";
        const pins = go_sum.parse(a, file, s.files.get(file).?, &message) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidInput => {
                s.invalid = try std.fmt.allocPrint(a, "its lock file cannot be read: {s}", .{message});
                return;
            },
        };
        for (pins) |p| {
            const key = try std.mem.concat(a, u8, &.{ p.module, " ", p.version });
            const entry = try s.sums.getOrPut(a, key);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(a, try std.mem.concat(a, u8, &.{ if (p.kind == .mod) "mod " else "zip ", p.hash }));
        }
    }
    var it = s.sums.valueIterator();
    while (it.next()) |list| {
        std.mem.sort([]const u8, list.items, {}, path.lessThan);
        var n: usize = 0;
        for (list.items) |item| {
            if (n > 0 and std.mem.eql(u8, list.items[n - 1], item)) continue;
            list.items[n] = item;
            n += 1;
        }
        list.shrinkRetainingCapacity(n);
    }
}
