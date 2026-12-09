const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const env_var = "SINDRI_CACHE_DIR";
pub const workspace_value = "workspace";
pub const shared_subdir = "sindri/store/v1";
pub const lock_name = "lock";

pub const Env = struct {
    cache_dir: ?[]const u8 = null,
    ci: ?[]const u8 = null,
    xdg_cache_home: ?[]const u8 = null,
    home: ?[]const u8 = null,

    pub fn fromMap(map: *const std.process.Environ.Map) Env {
        return .{
            .cache_dir = map.get(env_var),
            .ci = map.get("CI"),
            .xdg_cache_home = map.get("XDG_CACHE_HOME"),
            .home = map.get("HOME"),
        };
    }
};

pub fn resolve(gpa: Allocator, ws_root: []const u8, env: Env, ci_flag: bool) ![]u8 {
    if (nonEmpty(env.cache_dir)) |dir| {
        if (std.mem.eql(u8, dir, workspace_value)) return workspaceStore(gpa, ws_root);
        return Io.Dir.path.resolve(gpa, &.{ ws_root, dir });
    }
    if (ci_flag or isTruthy(env.ci)) return workspaceStore(gpa, ws_root);
    if (nonEmpty(env.xdg_cache_home)) |xdg| {
        if (Io.Dir.path.isAbsolute(xdg)) return Io.Dir.path.resolve(gpa, &.{ xdg, shared_subdir });
    }
    if (nonEmpty(env.home)) |home| return Io.Dir.path.resolve(gpa, &.{ home, ".cache", shared_subdir });
    return workspaceStore(gpa, ws_root);
}

pub fn workspaceStore(gpa: Allocator, ws_root: []const u8) ![]u8 {
    return Io.Dir.path.join(gpa, &.{ ws_root, ".sindri" });
}

fn nonEmpty(v: ?[]const u8) ?[]const u8 {
    const s = v orelse return null;
    return if (s.len > 0) s else null;
}

fn isTruthy(v: ?[]const u8) bool {
    const s = nonEmpty(v) orelse return false;
    return !std.ascii.eqlIgnoreCase(s, "false") and !std.mem.eql(u8, s, "0");
}

pub fn lock(io: Io, store: Io.Dir, mode: Io.File.Lock) !Io.File {
    const file = try openLockFile(io, store, lock_name);
    errdefer file.close(io);
    try file.lock(io, mode);
    return file;
}

pub fn openLockFile(io: Io, dir: Io.Dir, sub_path: []const u8) !Io.File {
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        if (dir.openFile(io, sub_path, .{})) |f| return f else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        if (dir.createFile(io, sub_path, .{ .truncate = false })) |f| return f else |err| switch (err) {
            error.FileNotFound => if (attempts == 100) return err,
            else => return err,
        }
    }
}

pub const Area = enum {
    blobs,
    action_cache,
    rule_cache,
    toolchains,
    rules,

    pub fn label(a: Area) []const u8 {
        return switch (a) {
            .blobs => "CAS blobs (cas/blobs)",
            .action_cache => "action cache (cas/ac)",
            .rule_cache => "rule caches (cache/)",
            .toolchains => "toolchains and package stores (toolchains/)",
            .rules => "rules archives (rules/)",
        };
    }
};

pub const area_count = std.enums.values(Area).len;

pub const Entry = struct {
    area: Area,
    path: []const u8,
    bytes: u64,
    last_used: i96,
};

fn lruOrder(gpa: Allocator, entries: []const Entry) ![]usize {
    const order = try gpa.alloc(usize, entries.len);
    for (order, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order, entries, struct {
        fn lessThan(es: []const Entry, a: usize, b: usize) bool {
            if (es[a].last_used != es[b].last_used) return es[a].last_used < es[b].last_used;
            return std.mem.order(u8, es[a].path, es[b].path) == .lt;
        }
    }.lessThan);
    return order;
}

pub fn collect(io: Io, arena: Allocator, store: Io.Dir) ![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    try collectFiles(io, arena, store, "cas/blobs", .blobs, &out);
    try collectFiles(io, arena, store, "cas/ac", .action_cache, &out);
    for ([_][]const u8{ "cache/rules", "cache/modules", "cache/eval", "cache/pins/sha512" }) |sub|
        try collectFiles(io, arena, store, sub, .rule_cache, &out);
    try collectTrees(io, arena, store, "toolchains", .toolchains, &out);
    try collectTrees(io, arena, store, "rules", .rules, &out);
    return out.toOwnedSlice(arena);
}

fn isLeftover(name: []const u8) bool {
    return std.mem.startsWith(u8, name, ".tmp") or std.mem.startsWith(u8, name, ".lock-") or
        std.mem.find(u8, name, ".tmp-") != null;
}

fn collectFiles(io: Io, arena: Allocator, store: Io.Dir, sub: []const u8, area: Area, out: *std.ArrayList(Entry)) !void {
    var dir = store.openDir(io, sub, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file or isLeftover(e.name)) continue;
        const st = dir.statFile(io, e.name, .{}) catch continue;
        try out.append(arena, .{
            .area = area,
            .path = try Io.Dir.path.join(arena, &.{ sub, e.name }),
            .bytes = st.size,
            .last_used = lastUsed(st),
        });
    }
}

fn collectTrees(io: Io, arena: Allocator, store: Io.Dir, sub_dir: []const u8, area: Area, out: *std.ArrayList(Entry)) !void {
    var dir = store.openDir(io, sub_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .directory or isLeftover(e.name)) continue;
        const st = dir.statFile(io, e.name, .{}) catch continue;
        var sub = dir.openDir(io, e.name, .{ .iterate = true }) catch continue;
        defer sub.close(io);
        var bytes: u64 = 0;
        var last_used = lastUsed(st);
        var walker = try sub.walk(arena);
        defer walker.deinit();
        while (try walker.next(io)) |w| {
            if (w.kind != .file) continue;
            const fst = sub.statFile(io, w.path, .{}) catch continue;
            bytes += fst.size;
        }
        var tree_buf: [Io.Dir.max_name_bytes]u8 = undefined;
        const tree_name = std.fmt.bufPrint(&tree_buf, "{s}.tree", .{e.name}) catch e.name;
        if (dir.statFile(io, tree_name, .{})) |tst| {
            bytes += tst.size;
            last_used = @max(last_used, lastUsed(tst));
        } else |_| {}
        try out.append(arena, .{
            .area = area,
            .path = try Io.Dir.path.join(arena, &.{ sub_dir, e.name }),
            .bytes = bytes,
            .last_used = last_used,
        });
    }
}

fn lastUsed(st: Io.File.Stat) i96 {
    const m = st.mtime.nanoseconds;
    const a = if (st.atime) |t| t.nanoseconds else m;
    return @max(a, m);
}

pub const GcResult = struct {
    deleted: usize = 0,
    freed_bytes: u64 = 0,
    left_bytes: u64 = 0,
    leftovers: usize = 0,
};

pub fn gc(io: Io, gpa: Allocator, store: Io.Dir, max_bytes: u64) !GcResult {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var result: GcResult = .{ .leftovers = try removeLeftovers(io, gpa, store) };
    const entries = try collect(io, arena, store);
    var total: u64 = 0;
    for (entries) |e| total += e.bytes;
    var deleted_blob = false;
    for (try lruOrder(arena, entries)) |i| {
        if (total <= max_bytes) break;
        const e = entries[i];
        if (e.area == .toolchains or e.area == .rules) {
            deleteTreeForce(io, store, e.path);
            if (store.statFile(io, e.path, .{})) |_| continue else |_| {}
            const tree_path = try std.fmt.allocPrint(arena, "{s}.tree", .{e.path});
            store.deleteFile(io, tree_path) catch {};
        } else {
            store.deleteFile(io, e.path) catch continue;
            if (e.area == .blobs) deleted_blob = true;
        }
        result.deleted += 1;
        result.freed_bytes += e.bytes;
        total -= e.bytes;
    }
    if (deleted_blob) try deleteTreeFiles(io, gpa, store);
    result.left_bytes = total;
    return result;
}

fn deleteTreeFiles(io: Io, gpa: Allocator, store: Io.Dir) !void {
    var dir = store.openDir(io, "toolchains", .{ .iterate = true }) catch return;
    defer dir.close(io);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind == .file and std.mem.endsWith(u8, e.name, ".tree")) try names.append(arena_state.allocator(), try arena_state.allocator().dupe(u8, e.name));
    }
    for (names.items) |name| dir.deleteFile(io, name) catch {};
}

fn removeLeftovers(io: Io, gpa: Allocator, store: Io.Dir) !usize {
    var removed: usize = 0;
    for ([_][]const u8{ "cas/tmp", "toolchains", "rules", "cache/eval", "cache/pins/sha512", retired_bun_index }) |sub| {
        var dir = store.openDir(io, sub, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        const everything = std.mem.eql(u8, sub, "cas/tmp") or std.mem.eql(u8, sub, retired_bun_index);
        var names: std.ArrayList([]const u8) = .empty;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            if (everything or isLeftover(e.name)) try names.append(arena, try arena.dupe(u8, e.name));
        }
        for (names.items) |name| {
            deleteTreeForce(io, dir, name);
            removed += 1;
        }
    }
    store.deleteDir(io, retired_bun_index) catch {};
    return removed;
}

const retired_bun_index = "cache/bun-packages";

fn deleteTreeForce(io: Io, dir: Io.Dir, sub_path: []const u8) void {
    @import("../engine/externals.zig").deleteTreeForce(io, dir, sub_path);
}

pub const Total = struct { bytes: u64 = 0, count: usize = 0 };

pub fn totals(entries: []const Entry) [area_count]Total {
    var out: [area_count]Total = @splat(.{});
    for (entries) |e| {
        out[@backingInt(e.area)].bytes += e.bytes;
        out[@backingInt(e.area)].count += 1;
    }
    return out;
}

const testing = std.testing;

test "resolve: override, CI, XDG, HOME, then the workspace" {
    const gpa = testing.allocator;
    const Case = struct { env: Env, ci_flag: bool = false, want: []const u8 };
    const cases = [_]Case{
        .{ .env = .{ .home = "/home/u" }, .want = "/home/u/.cache/sindri/store/v1" },
        .{ .env = .{ .home = "/home/u", .xdg_cache_home = "/xdg" }, .want = "/xdg/sindri/store/v1" },
        .{ .env = .{ .home = "/home/u", .xdg_cache_home = "rel" }, .want = "/home/u/.cache/sindri/store/v1" },
        .{ .env = .{ .home = "/home/u", .ci = "true" }, .want = "/ws/.sindri" },
        .{ .env = .{ .home = "/home/u", .ci = "false" }, .want = "/home/u/.cache/sindri/store/v1" },
        .{ .env = .{ .home = "/home/u", .ci = "0" }, .want = "/home/u/.cache/sindri/store/v1" },
        .{ .env = .{ .home = "/home/u" }, .ci_flag = true, .want = "/ws/.sindri" },
        .{ .env = .{ .home = "/home/u", .ci = "true", .cache_dir = "/big/cache" }, .want = "/big/cache" },
        .{ .env = .{ .home = "/home/u", .cache_dir = "workspace" }, .want = "/ws/.sindri" },
        .{ .env = .{ .home = "/home/u", .cache_dir = "../shared" }, .want = "/shared" },
        .{ .env = .{ .home = "/home/u", .cache_dir = "" }, .want = "/home/u/.cache/sindri/store/v1" },
        .{ .env = .{}, .want = "/ws/.sindri" },
    };
    for (cases) |c| {
        const got = try resolve(gpa, "/ws", c.env, c.ci_flag);
        defer gpa.free(got);
        try testing.expectEqualStrings(c.want, got);
    }
}

test "lruOrder puts the least recently used entry first and breaks ties by path" {
    const gpa = testing.allocator;
    const entries = [_]Entry{
        .{ .area = .blobs, .path = "cas/blobs/new", .bytes = 40, .last_used = 300 },
        .{ .area = .toolchains, .path = "toolchains/old", .bytes = 50, .last_used = 100 },
        .{ .area = .action_cache, .path = "cas/ac/mid", .bytes = 30, .last_used = 200 },
        .{ .area = .action_cache, .path = "cas/ac/also-mid", .bytes = 10, .last_used = 200 },
    };
    const order = try lruOrder(gpa, &entries);
    defer gpa.free(order);
    try testing.expectEqualSlices(usize, &.{ 1, 3, 2, 0 }, order);
}

test "gc removes leftovers and evicts until the store fits; a later read is a miss, not an error" {
    const gpa = testing.allocator;
    const io = testing.io;
    const local_cas = @import("local_cas.zig");
    const action_cache = @import("action_cache.zig");
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const store_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(store_path);

    var cas = try local_cas.LocalCas.open(io, gpa, store_path);
    const small = try cas.putBytes(io, "small");
    const big = try cas.putBytes(io, "a much bigger blob that does not fit");
    var ac = try action_cache.ActionCache.open(io, gpa, store_path);
    var result: action_cache.ActionResult = .{
        .arena = .init(gpa),
        .output_files = &.{.{ .path = "out", .digest = big }},
        .exit_code = 0,
        .stdout_digest = small,
        .stderr_digest = small,
    };
    defer result.arena.deinit();
    const key = @import("digest.zig").Digest.fromBytes("action");
    try ac.put(io, key, &result);
    try tmp.dir.writeFile(io, .{ .sub_path = "cas/tmp/blob-1-1", .data = "partial" });
    try tmp.dir.createDirPath(io, "toolchains/.tmp-extract-1-1/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "toolchains/.lock-abc", .data = "" });
    try tmp.dir.createDirPath(io, "toolchains/abc/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "toolchains/abc/bin/tool", .data = "0123456789" });
    try tmp.dir.writeFile(io, .{ .sub_path = "toolchains/abc.tree", .data = "x" });
    try tmp.dir.createDirPath(io, "cache/pins/sha512");
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/pins/sha512/ab12", .data = "index line" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/pins/sha512/.tmp-1-1", .data = "partial" });
    try tmp.dir.createDirPath(io, "cache/bun-packages");
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/bun-packages/cd34", .data = "old index line" });
    ac.deinit(io);
    cas.deinit(io);

    const before = blk: {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const entries = try collect(io, arena.allocator(), tmp.dir);
        try testing.expectEqual(@as(usize, 5), entries.len);
        var t: u64 = 0;
        for (entries) |e| t += e.bytes;
        break :blk t;
    };

    const unlimited = try gc(io, gpa, tmp.dir, std.math.maxInt(u64));
    try testing.expectEqual(@as(usize, 5), unlimited.leftovers);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "cache/bun-packages", .{}));
    try testing.expectEqual(@as(usize, 0), unlimited.deleted);
    try testing.expectEqual(before, unlimited.left_bytes);

    const emptied = try gc(io, gpa, tmp.dir, 0);
    try testing.expectEqual(@as(usize, 5), emptied.deleted);
    try testing.expectEqual(@as(u64, 0), emptied.left_bytes);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "toolchains/abc", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "toolchains/abc.tree", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "cache/pins/sha512/ab12", .{}));

    cas = try local_cas.LocalCas.open(io, gpa, store_path);
    defer cas.deinit(io);
    ac = try action_cache.ActionCache.open(io, gpa, store_path);
    defer ac.deinit(io);
    try testing.expect(try ac.get(io, gpa, &cas, key) == null);
}

test "gc keeps a recently used toolchain but drops every cached tree digest when it deletes blobs" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cas/blobs");
    try tmp.dir.writeFile(io, .{ .sub_path = "cas/blobs/old", .data = "old blob" });
    try tmp.dir.createDirPath(io, "toolchains/used/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "toolchains/used/bin/tool", .data = "tool" });
    try tmp.dir.writeFile(io, .{ .sub_path = "toolchains/used.tree", .data = "root 1" });
    const later: Io.Timestamp = .{ .nanoseconds = std.math.maxInt(i64) };
    try tmp.dir.setTimestamps(io, "toolchains/used", .{ .access_timestamp = .{ .new = later }, .modify_timestamp = .{ .new = later } });
    try tmp.dir.setTimestamps(io, "toolchains/used.tree", .{ .access_timestamp = .{ .new = later }, .modify_timestamp = .{ .new = later } });

    const r = try gc(io, gpa, tmp.dir, "tool".len + "root 1".len);
    try testing.expectEqual(@as(usize, 1), r.deleted);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "cas/blobs/old", .{}));
    _ = try tmp.dir.statFile(io, "toolchains/used/bin/tool", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "toolchains/used.tree", .{}));
}

test "gc evicts a least recently used read-only rules tree whole and keeps a recent one" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer deleteTreeForce(io, tmp.dir, "rules");
    for ([_][]const u8{ "old", "new" }) |name| {
        var buf: [64]u8 = undefined;
        try tmp.dir.createDirPath(io, try std.fmt.bufPrint(&buf, "rules/{s}/sindri-rule", .{name}));
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&buf, "rules/{s}/sindri-rule/root.zig", .{name}), .data = "main" });
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&buf, "rules/{s}/.extracted", .{name}), .data = name });
        const externals = @import("../engine/externals.zig");
        var tree_buf: [64]u8 = undefined;
        const tree = try std.fmt.bufPrint(&tree_buf, "rules/{s}", .{name});
        {
            var sub = try tmp.dir.openDir(io, tree, .{ .iterate = true });
            defer sub.close(io);
            try externals.makeChildrenReadOnly(io, sub);
        }
        try externals.seal(io, tmp.dir, tree, try std.fmt.bufPrint(&buf, "{s}/" ++ externals.marker_name, .{tree}));
    }
    const earlier: Io.Timestamp = .{ .nanoseconds = 1 };
    const later: Io.Timestamp = .{ .nanoseconds = std.math.maxInt(i64) };
    try tmp.dir.setTimestamps(io, "rules/old", .{ .access_timestamp = .{ .new = earlier }, .modify_timestamp = .{ .new = earlier } });
    try tmp.dir.setTimestamps(io, "rules/new", .{ .access_timestamp = .{ .new = later }, .modify_timestamp = .{ .new = later } });

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const before = totals(try collect(io, arena.allocator(), tmp.dir));
    try testing.expectEqual(@as(usize, 2), before[@backingInt(Area.rules)].count);

    const r = try gc(io, gpa, tmp.dir, "main".len + "new".len);
    try testing.expectEqual(@as(usize, 1), r.deleted);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "rules/old", .{}));
    _ = try tmp.dir.statFile(io, "rules/new/sindri-rule/root.zig", .{});
}
