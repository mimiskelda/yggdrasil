const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const digest_mod = @import("digest.zig");
const local_cas = @import("local_cas.zig");
const path_mod = @import("../loader/path.zig");

pub const Digest = digest_mod.Digest;
pub const LocalCas = local_cas.LocalCas;

pub const cache_dir = ".sindri/cache";
pub const cache_file = "source-stat";

const header = "sindri-source-stat-cache v1\n";

pub const racy_margin_ns: i96 = 2 * std.time.ns_per_s;

pub const StatKey = struct {
    size: u64,
    mtime_ns: i96,
    ctime_ns: i96,
    inode: Io.File.INode,

    pub fn fromStat(st: Io.File.Stat) StatKey {
        return .{
            .size = st.size,
            .mtime_ns = st.mtime.nanoseconds,
            .ctime_ns = st.ctime.nanoseconds,
            .inode = st.inode,
        };
    }

    pub fn eql(a: StatKey, b: StatKey) bool {
        return a.size == b.size and a.mtime_ns == b.mtime_ns and
            a.ctime_ns == b.ctime_ns and a.inode == b.inode;
    }
};

pub const Entry = struct {
    stat: StatKey,
    digest: Digest,
    recorded_ns: i96,
};

pub const Source = struct {
    digest: Digest,
    permissions: Io.File.Permissions,
};

pub fn isTrustworthy(stat: StatKey, recorded_ns: i96) bool {
    const limit = recorded_ns -| racy_margin_ns;
    return stat.mtime_ns < limit and stat.ctime_ns < limit;
}

pub fn entryUsable(entry: Entry, current: StatKey, now_ns: i96) bool {
    return entry.stat.eql(current) and
        entry.digest.size_bytes == current.size and
        entry.recorded_ns <= now_ns and
        isTrustworthy(entry.stat, entry.recorded_ns);
}

pub const EntryMap = std.StringHashMapUnmanaged(Entry);

pub fn serialize(gpa: Allocator, entries: *const EntryMap) Allocator.Error![]u8 {
    var rows: std.ArrayList(EntryMap.Entry) = .empty;
    defer rows.deinit(gpa);
    try rows.ensureTotalCapacity(gpa, entries.count());
    var it = entries.iterator();
    while (it.next()) |row| {
        const path = row.key_ptr.*;
        if (path.len == 0 or std.mem.findScalar(u8, path, '\n') != null) continue;
        rows.appendAssumeCapacity(row);
    }
    std.mem.sort(EntryMap.Entry, rows.items, {}, struct {
        fn lessThan(_: void, a: EntryMap.Entry, b: EntryMap.Entry) bool {
            return std.mem.lessThan(u8, a.key_ptr.*, b.key_ptr.*);
        }
    }.lessThan);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    w.writeAll(header) catch return error.OutOfMemory;
    for (rows.items) |row| {
        const path = row.key_ptr.*;
        const e = row.value_ptr.*;
        w.print("{s} {d} {d} {d} {d} {d} {s}\n", .{
            &e.digest.toHex(), e.stat.size, e.stat.mtime_ns, e.stat.ctime_ns, e.stat.inode, e.recorded_ns, path,
        }) catch return error.OutOfMemory;
    }
    var checksum: [32]u8 = undefined;
    Sha256.hash(out.written(), &checksum, .{});
    w.print("end {d} {s}\n", .{ rows.items.len, &Digest.hashToHex(checksum) }) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

pub const ParseError = error{ InvalidCacheFile, OutOfMemory };

pub fn parse(gpa: Allocator, arena: Allocator, bytes: []const u8) ParseError!EntryMap {
    if (!std.mem.startsWith(u8, bytes, header)) return error.InvalidCacheFile;
    if (bytes.len == 0 or bytes[bytes.len - 1] != '\n') return error.InvalidCacheFile;

    const body_end = if (std.mem.findScalarLast(u8, bytes[0 .. bytes.len - 1], '\n')) |i| i + 1 else return error.InvalidCacheFile;
    if (body_end < header.len) return error.InvalidCacheFile;
    const footer = bytes[body_end .. bytes.len - 1];
    var footer_it = std.mem.splitScalar(u8, footer, ' ');
    if (!std.mem.eql(u8, footer_it.next() orelse "", "end")) return error.InvalidCacheFile;
    const count = parseInt(usize, footer_it.next()) orelse return error.InvalidCacheFile;
    const checksum_hex = footer_it.next() orelse return error.InvalidCacheFile;
    if (footer_it.next() != null) return error.InvalidCacheFile;
    const expected_checksum = Digest.parseHexHash(checksum_hex) catch return error.InvalidCacheFile;
    var actual_checksum: [32]u8 = undefined;
    Sha256.hash(bytes[0..body_end], &actual_checksum, .{});
    if (!Digest.hashEql(expected_checksum, actual_checksum)) return error.InvalidCacheFile;

    var map: EntryMap = .empty;
    errdefer map.deinit(gpa);

    const body = bytes[header.len..body_end];
    if (count > body.len / Digest.hex_len) return error.InvalidCacheFile;
    if (body.len == 0) return map;
    try map.ensureTotalCapacity(gpa, @intCast(count));

    var lines = std.mem.splitScalar(u8, body[0 .. body.len - 1], '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        const parsed = parseLine(line) orelse return error.InvalidCacheFile;
        const gop = try map.getOrPut(gpa, parsed.path);
        if (gop.found_existing) return error.InvalidCacheFile;
        gop.key_ptr.* = try arena.dupe(u8, parsed.path);
        gop.value_ptr.* = parsed.entry;
        n += 1;
    }
    if (n != count) return error.InvalidCacheFile;
    return map;
}

fn parseInt(comptime T: type, field: ?[]const u8) ?T {
    const s = field orelse return null;
    if (s.len == 0) return null;
    for (s, 0..) |c, i| {
        if (!(std.ascii.isDigit(c) or (c == '-' and i == 0 and s.len > 1))) return null;
    }
    return std.fmt.parseInt(T, s, 10) catch null;
}

fn parseLine(line: []const u8) ?struct { path: []const u8, entry: Entry } {
    var rest = line;
    var fields: [6][]const u8 = undefined;
    for (&fields) |*f| {
        const sp = std.mem.findScalar(u8, rest, ' ') orelse return null;
        f.* = rest[0..sp];
        rest = rest[sp + 1 ..];
    }
    const path = rest;
    if (path.len == 0) return null;
    const hash = Digest.parseHexHash(fields[0]) catch return null;
    const size = parseInt(u64, fields[1]) orelse return null;
    const entry: Entry = .{
        .digest = .{ .hash = hash, .size_bytes = size },
        .stat = .{
            .size = size,
            .mtime_ns = parseInt(i96, fields[2]) orelse return null,
            .ctime_ns = parseInt(i96, fields[3]) orelse return null,
            .inode = parseInt(Io.File.INode, fields[4]) orelse return null,
        },
        .recorded_ns = parseInt(i96, fields[5]) orelse return null,
    };
    return .{ .path = path, .entry = entry };
}

const Ingested = struct {
    source: Source,
    within: bool,
};

pub const SourceCache = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    entries: EntryMap = .empty,
    ingested: std.StringHashMapUnmanaged(Ingested) = .empty,
    contained_dirs: std.StringHashMapUnmanaged(void) = .empty,
    ws_real: ?[]const u8 = null,
    now_ns: i96,
    dirty: bool = false,
    files_hashed: usize = 0,

    pub fn initEmpty(gpa: Allocator, now_ns: i96) SourceCache {
        return .{ .gpa = gpa, .arena = .init(gpa), .now_ns = now_ns };
    }

    pub fn load(io: Io, gpa: Allocator, ws_dir: Io.Dir) Allocator.Error!SourceCache {
        var self = initEmpty(gpa, Io.Timestamp.now(io, .real).nanoseconds);
        errdefer self.deinit();
        const bytes = ws_dir.readFileAlloc(io, cache_dir ++ "/" ++ cache_file, gpa, .limited(1 << 30)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self,
        };
        defer gpa.free(bytes);
        self.entries = parse(gpa, self.arena.allocator(), bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCacheFile => .empty,
        };
        return self;
    }

    pub fn deinit(self: *SourceCache) void {
        self.entries.deinit(self.gpa);
        self.ingested.deinit(self.gpa);
        self.contained_dirs.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn ingest(self: *SourceCache, io: Io, cas: *LocalCas, ws_dir: Io.Dir, rel_path: []const u8) !Source {
        return self.ingestFrom(io, cas, ws_dir, rel_path, false);
    }

    pub fn ingestWithin(self: *SourceCache, io: Io, cas: *LocalCas, ws_dir: Io.Dir, rel_path: []const u8) !Source {
        return self.ingestFrom(io, cas, ws_dir, rel_path, true);
    }

    fn ingestFrom(self: *SourceCache, io: Io, cas: *LocalCas, ws_dir: Io.Dir, rel_path: []const u8, comptime within: bool) !Source {
        if (within and !path_mod.isCleanRelativePath(rel_path)) return error.SourceOutsideWorkspace;
        const memo = try self.ingested.getOrPut(self.gpa, rel_path);
        if (memo.found_existing) {
            if (within and !memo.value_ptr.within) {
                _ = try self.containedStat(io, ws_dir, rel_path, null);
                memo.value_ptr.within = true;
            }
            return memo.value_ptr.source;
        }
        errdefer self.ingested.removeByPtr(memo.key_ptr);

        const probed = self.probe(io, cas, ws_dir, rel_path, within, null) catch |err| {
            if (err == error.FileNotFound and self.entries.remove(rel_path)) self.dirty = true;
            return err;
        };
        return self.record(memo.key_ptr, memo.value_ptr, rel_path, probed, within);
    }

    pub fn prefetchWithin(self: *SourceCache, io: Io, cas: *LocalCas, ws_dir: Io.Dir, rel_paths: []const []const u8, jobs: usize) Allocator.Error!void {
        var pending: std.ArrayList(Pending) = .empty;
        defer pending.deinit(self.gpa);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(self.gpa);
        for (rel_paths) |rel_path| {
            if (!path_mod.isCleanRelativePath(rel_path) or self.ingested.contains(rel_path)) continue;
            const gop = try seen.getOrPut(self.gpa, rel_path);
            if (gop.found_existing) continue;
            try pending.append(self.gpa, .{ .path = rel_path });
        }
        if (pending.items.len == 0) return;
        _ = self.workspaceReal(io, ws_dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };

        var lock: Io.Mutex = .init;
        var next: std.atomic.Value(usize) = .init(0);
        {
            var group: Io.Group = .init;
            defer group.cancel(io);
            for (1..@max(1, @min(jobs, pending.items.len))) |_| {
                group.concurrent(io, probeWorker, .{ self, io, cas, ws_dir, pending.items, &next, &lock }) catch break;
            }
            probeWorker(self, io, cas, ws_dir, pending.items, &next, &lock);
            group.await(io) catch {};
        }

        for (pending.items) |p| {
            const probed = p.probed orelse continue;
            const memo = try self.ingested.getOrPut(self.gpa, p.path);
            if (memo.found_existing) continue;
            errdefer self.ingested.removeByPtr(memo.key_ptr);
            _ = try self.record(memo.key_ptr, memo.value_ptr, p.path, probed, true);
        }
    }

    const Pending = struct {
        path: []const u8,
        probed: ?Probed = null,
    };

    const Probed = struct {
        stat: Io.File.Stat,
        digest: Digest,
        hashed: bool,
    };

    fn probeWorker(self: *SourceCache, io: Io, cas: *LocalCas, ws_dir: Io.Dir, pending: []Pending, next: *std.atomic.Value(usize), lock: *Io.Mutex) void {
        while (true) {
            const i = next.fetchAdd(1, .monotonic);
            if (i >= pending.len) return;
            pending[i].probed = self.probe(io, cas, ws_dir, pending[i].path, true, lock) catch null;
        }
    }

    fn probe(self: *SourceCache, io: Io, cas: *LocalCas, ws_dir: Io.Dir, rel_path: []const u8, comptime within: bool, lock: ?*Io.Mutex) !Probed {
        const st = if (within) try self.containedStat(io, ws_dir, rel_path, lock) else try ws_dir.statFile(io, rel_path, .{});
        if (self.entries.get(rel_path)) |e| {
            if (entryUsable(e, StatKey.fromStat(st), self.now_ns) and cas.contains(io, e.digest))
                return .{ .stat = st, .digest = e.digest, .hashed = false };
        }
        return .{ .stat = st, .digest = try cas.putFile(io, ws_dir, rel_path), .hashed = true };
    }

    fn record(self: *SourceCache, memo_key: *[]const u8, memo_value: *Ingested, rel_path: []const u8, probed: Probed, within: bool) Allocator.Error!Source {
        if (probed.hashed) self.files_hashed += 1;
        const key = StatKey.fromStat(probed.stat);
        const digest = probed.digest;
        const slot = self.entries.getEntry(rel_path);
        const usable = if (slot) |e| entryUsable(e.value_ptr.*, key, self.now_ns) else false;

        const fresh: Entry = .{ .stat = key, .digest = digest, .recorded_ns = self.now_ns };
        const storable = isTrustworthy(key, self.now_ns) and digest.size_bytes == key.size;
        const path_owned = if (slot) |e| owned: {
            const k = e.key_ptr.*;
            if (!storable) {
                self.entries.removeByPtr(e.key_ptr);
                self.dirty = true;
            } else if (!(usable and e.value_ptr.digest.eql(digest))) {
                e.value_ptr.* = fresh;
                self.dirty = true;
            }
            break :owned k;
        } else owned: {
            const k = try self.arena.allocator().dupe(u8, rel_path);
            if (storable) {
                try self.entries.put(self.gpa, k, fresh);
                self.dirty = true;
            }
            break :owned k;
        };

        const source: Source = .{ .digest = digest, .permissions = probed.stat.permissions };
        memo_key.* = path_owned;
        memo_value.* = .{ .source = source, .within = within };
        return source;
    }

    fn containedStat(self: *SourceCache, io: Io, ws_dir: Io.Dir, rel_path: []const u8, lock: ?*Io.Mutex) !Io.File.Stat {
        const own = try ws_dir.statFile(io, rel_path, .{ .follow_symlinks = false });
        const parent = Io.Dir.path.dirnamePosix(rel_path) orelse "";
        if (parent.len > 0 and !self.isContainedDir(io, parent, lock)) {
            try self.requireInside(io, ws_dir, parent, true);
            try self.markContainedDir(io, parent, lock);
        }
        if (own.kind != .sym_link) return own;
        try self.requireInside(io, ws_dir, rel_path, false);
        return ws_dir.statFile(io, rel_path, .{});
    }

    fn isContainedDir(self: *SourceCache, io: Io, dir: []const u8, lock: ?*Io.Mutex) bool {
        if (lock) |l| l.lockUncancelable(io);
        defer if (lock) |l| l.unlock(io);
        return self.contained_dirs.contains(dir);
    }

    fn markContainedDir(self: *SourceCache, io: Io, dir: []const u8, lock: ?*Io.Mutex) Allocator.Error!void {
        if (lock) |l| l.lockUncancelable(io);
        defer if (lock) |l| l.unlock(io);
        const gop = try self.contained_dirs.getOrPut(self.gpa, dir);
        if (gop.found_existing) return;
        gop.key_ptr.* = self.arena.allocator().dupe(u8, dir) catch |err| {
            self.contained_dirs.removeByPtr(gop.key_ptr);
            return err;
        };
    }

    fn workspaceReal(self: *SourceCache, io: Io, ws_dir: Io.Dir) ![]const u8 {
        if (self.ws_real) |r| return r;
        const r = try ws_dir.realPathFileAlloc(io, ".", self.arena.allocator());
        self.ws_real = r;
        return r;
    }

    fn requireInside(self: *SourceCache, io: Io, ws_dir: Io.Dir, rel_path: []const u8, root_allowed: bool) !void {
        const root = try self.workspaceReal(io, ws_dir);
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const n = try ws_dir.realPathFile(io, rel_path, &buf);
        const real = buf[0..n];
        if (root_allowed and std.mem.eql(u8, real, root)) return;
        if (!path_mod.isWithinRoot(root, real)) return error.SourceOutsideWorkspace;
    }

    pub fn save(self: *SourceCache, io: Io, ws_dir: Io.Dir) !void {
        if (!self.dirty) return;
        const bytes = try serialize(self.gpa, &self.entries);
        defer self.gpa.free(bytes);

        try ws_dir.createDirPath(io, cache_dir);
        var dir = try ws_dir.openDir(io, cache_dir, .{});
        defer dir.close(io);

        try LocalCas.writeFileAtomic(io, dir, "." ++ cache_file ++ ".tmp", dir, cache_file, bytes, .{});
        self.dirty = false;
    }
};

const testing = std.testing;
const s_ns: i96 = std.time.ns_per_s;

fn testEntry(stat: StatKey, recorded_ns: i96) Entry {
    return .{ .stat = stat, .digest = .{ .hash = @splat(0xab), .size_bytes = stat.size }, .recorded_ns = recorded_ns };
}

test "isTrustworthy rejects stats not strictly older than recording time minus the margin" {
    const recorded = 1_000 * s_ns;
    const old: StatKey = .{ .size = 1, .mtime_ns = recorded - 10 * s_ns, .ctime_ns = recorded - 10 * s_ns, .inode = 1 };
    try testing.expect(isTrustworthy(old, recorded));

    var racy_mtime = old;
    racy_mtime.mtime_ns = recorded - racy_margin_ns;
    try testing.expect(!isTrustworthy(racy_mtime, recorded));
    racy_mtime.mtime_ns = recorded - racy_margin_ns - 1;
    try testing.expect(isTrustworthy(racy_mtime, recorded));

    var racy_ctime = old;
    racy_ctime.ctime_ns = recorded - 1;
    try testing.expect(!isTrustworthy(racy_ctime, recorded));

    var future = old;
    future.mtime_ns = recorded + s_ns;
    try testing.expect(!isTrustworthy(future, recorded));
}

test "entryUsable requires every stat field to match and a trustworthy, non-future recording" {
    const recorded = 1_000 * s_ns;
    const now = recorded + 60 * s_ns;
    const stat: StatKey = .{ .size = 42, .mtime_ns = 900 * s_ns, .ctime_ns = 901 * s_ns, .inode = 7 };
    const entry = testEntry(stat, recorded);
    try testing.expect(entryUsable(entry, stat, now));

    var other = stat;
    other.size = 43;
    try testing.expect(!entryUsable(entry, other, now));
    other = stat;
    other.mtime_ns += 1;
    try testing.expect(!entryUsable(entry, other, now));
    other = stat;
    other.ctime_ns += 1;
    try testing.expect(!entryUsable(entry, other, now));
    other = stat;
    other.inode = 8;
    try testing.expect(!entryUsable(entry, other, now));

    var racy_stat = stat;
    racy_stat.mtime_ns = recorded - 1;
    try testing.expect(!entryUsable(testEntry(racy_stat, recorded), racy_stat, now));

    try testing.expect(!entryUsable(entry, stat, recorded - 1));

    var bad = entry;
    bad.digest.size_bytes = 41;
    try testing.expect(!entryUsable(bad, stat, now));
}

test "serialize/parse round-trips entries, including paths with spaces and negative times" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var map: EntryMap = .empty;
    defer map.deinit(testing.allocator);
    try map.put(testing.allocator, "b/file with spaces.txt", testEntry(.{ .size = 3, .mtime_ns = -5, .ctime_ns = 12, .inode = 99 }, 77));
    try map.put(testing.allocator, "a.txt", testEntry(.{ .size = 0, .mtime_ns = 1, .ctime_ns = 2, .inode = 3 }, 4));
    try map.put(testing.allocator, "bad\nnewline", testEntry(.{ .size = 0, .mtime_ns = 1, .ctime_ns = 2, .inode = 3 }, 4));

    const bytes = try serialize(testing.allocator, &map);
    defer testing.allocator.free(bytes);

    var parsed = try parse(testing.allocator, arena.allocator(), bytes);
    defer parsed.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 2), parsed.count());
    try testing.expect(parsed.get("bad\nnewline") == null);
    for ([_][]const u8{ "a.txt", "b/file with spaces.txt" }) |p| {
        const want = map.get(p).?;
        const got = parsed.get(p).?;
        try testing.expect(got.stat.eql(want.stat));
        try testing.expect(got.digest.eql(want.digest));
        try testing.expectEqual(want.recorded_ns, got.recorded_ns);
    }

    const again = try serialize(testing.allocator, &parsed);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(bytes, again);

    var empty: EntryMap = .empty;
    const empty_bytes = try serialize(testing.allocator, &empty);
    defer testing.allocator.free(empty_bytes);
    var empty_parsed = try parse(testing.allocator, arena.allocator(), empty_bytes);
    defer empty_parsed.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0), empty_parsed.count());
}

test "parse rejects truncated, corrupted, unknown-version and duplicate-entry files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = testing.allocator;
    var map: EntryMap = .empty;
    defer map.deinit(gpa);
    try map.put(gpa, "x.txt", testEntry(.{ .size = 5, .mtime_ns = 10, .ctime_ns = 11, .inode = 12 }, 13));
    try map.put(gpa, "y.txt", testEntry(.{ .size = 6, .mtime_ns = 20, .ctime_ns = 21, .inode = 22 }, 23));
    const good = try serialize(gpa, &map);
    defer gpa.free(good);

    for (0..good.len) |len| {
        try testing.expectError(error.InvalidCacheFile, parse(gpa, arena.allocator(), good[0..len]));
    }

    const flipped = try gpa.dupe(u8, good);
    defer gpa.free(flipped);
    for (0..flipped.len) |i| {
        flipped[i] ^= 0x01;
        try testing.expectError(error.InvalidCacheFile, parse(gpa, arena.allocator(), flipped));
        flipped[i] ^= 0x01;
    }

    const v2 = try std.mem.replaceOwned(u8, gpa, good, "cache v1", "cache v2");
    defer gpa.free(v2);
    try testing.expectError(error.InvalidCacheFile, parse(gpa, arena.allocator(), v2));

    const line = "abababababababababababababababababababababababababababababababab 1 1 1 1 1 dup.txt\n";
    var dup: Io.Writer.Allocating = .init(gpa);
    defer dup.deinit();
    try dup.writer.writeAll(header ++ line ++ line);
    var sum: [32]u8 = undefined;
    Sha256.hash(dup.written(), &sum, .{});
    try dup.writer.print("end 2 {s}\n", .{&Digest.hashToHex(sum)});
    try testing.expectError(error.InvalidCacheFile, parse(gpa, arena.allocator(), dup.written()));

    try testing.expectError(error.InvalidCacheFile, parse(gpa, arena.allocator(), ""));
    try testing.expectError(error.InvalidCacheFile, parse(gpa, arena.allocator(), "garbage\n"));
}

const IngestFixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    cas: LocalCas,

    fn init(content: []const u8) !IngestFixture {
        const io = testing.io;
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
        errdefer testing.allocator.free(root);
        try tmp.dir.writeFile(io, .{ .sub_path = "src.txt", .data = content });
        return .{ .tmp = tmp, .root = root, .cas = try LocalCas.init(io, testing.allocator, root) };
    }

    fn deinit(self: *IngestFixture) void {
        self.cas.deinit(testing.io);
        testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn currentStat(self: *IngestFixture) !StatKey {
        return StatKey.fromStat(try self.tmp.dir.statFile(testing.io, "src.txt", .{}));
    }

    fn laterCache(self: *IngestFixture) !SourceCache {
        const st = try self.currentStat();
        return SourceCache.initEmpty(testing.allocator, @max(st.mtime_ns, st.ctime_ns) + 10 * s_ns);
    }

    fn seed(self: *IngestFixture, cache: *SourceCache, st: StatKey, digest: Digest, recorded_ns: i96) !void {
        _ = self;
        const key = try cache.arena.allocator().dupe(u8, "src.txt");
        try cache.entries.put(testing.allocator, key, .{ .stat = st, .digest = digest, .recorded_ns = recorded_ns });
    }
};

test "ingest reuses a stored digest when stat matches and the blob is present (without reading the file)" {
    const io = testing.io;
    var fx = try IngestFixture.init("real content");
    defer fx.deinit();
    var cache = try fx.laterCache();
    defer cache.deinit();

    const decoy = try fx.cas.putBytes(io, "decoy bytes!");
    try testing.expectEqual(@as(u64, 12), decoy.size_bytes);
    const st = try fx.currentStat();
    try fx.seed(&cache, st, decoy, cache.now_ns - s_ns);

    const got = try cache.ingest(io, &fx.cas, fx.tmp.dir, "src.txt");
    try testing.expect(got.digest.eql(decoy));
}

test "ingest ignores a stored entry when the blob is missing, a stat field differs, or it is racy" {
    const io = testing.io;
    const content = "real content";
    const real = Digest.fromBytes(content);

    const Case = enum { blob_missing, size_differs, mtime_differs, inode_differs, racy };
    for (std.enums.values(Case)) |case| {
        var fx = try IngestFixture.init(content);
        defer fx.deinit();
        var cache = try fx.laterCache();
        defer cache.deinit();

        const decoy = try fx.cas.putBytes(io, &@as([content.len]u8, @splat('x')));
        const decoy_larger = try fx.cas.putBytes(io, &@as([content.len + 1]u8, @splat('x')));

        var st = try fx.currentStat();
        var recorded = cache.now_ns - s_ns;
        var entry_digest = decoy;
        switch (case) {
            .blob_missing => entry_digest = Digest.fromBytes(&@as([content.len]u8, @splat('y'))),
            .size_differs => {
                st.size += 1;
                entry_digest = decoy_larger;
            },
            .mtime_differs => st.mtime_ns -= 1,
            .inode_differs => st.inode +%= 1,
            .racy => recorded = st.mtime_ns,
        }
        try fx.seed(&cache, st, entry_digest, recorded);

        const got = try cache.ingest(io, &fx.cas, fx.tmp.dir, "src.txt");
        try testing.expect(got.digest.eql(real));
        try testing.expect(fx.cas.contains(io, real));
        try testing.expect(cache.entries.get("src.txt").?.digest.eql(real));
        try testing.expect(cache.dirty);
    }
}

test "isTrustworthy and entryUsable do not overflow on extreme recorded times" {
    const stat: StatKey = .{ .size = 1, .mtime_ns = 0, .ctime_ns = 0, .inode = 1 };
    try testing.expect(!isTrustworthy(stat, std.math.minInt(i96)));
    try testing.expect(!entryUsable(testEntry(stat, std.math.minInt(i96)), stat, 1_000 * s_ns));
    try testing.expect(!entryUsable(testEntry(stat, std.math.maxInt(i96)), stat, 1_000 * s_ns));
}

test "ingest replaces a correct but unusable entry, so the next run does not hash the file again" {
    const io = testing.io;
    const content = "real content";
    const real = Digest.fromBytes(content);

    const Case = enum { recorded_in_future, racy };
    for (std.enums.values(Case)) |case| {
        var fx = try IngestFixture.init(content);
        defer fx.deinit();
        const st = try fx.currentStat();
        _ = try fx.cas.putBytes(io, content);

        var first = try fx.laterCache();
        defer first.deinit();
        const recorded = switch (case) {
            .recorded_in_future => first.now_ns + 3600 * s_ns,
            .racy => st.mtime_ns,
        };
        try fx.seed(&first, st, real, recorded);
        const got = try first.ingest(io, &fx.cas, fx.tmp.dir, "src.txt");
        try testing.expect(got.digest.eql(real));
        try testing.expectEqual(@as(usize, 1), first.files_hashed);
        try testing.expect(first.dirty);
        try first.save(io, fx.tmp.dir);

        var second = try SourceCache.load(io, testing.allocator, fx.tmp.dir);
        defer second.deinit();
        second.now_ns = first.now_ns + s_ns;
        _ = try second.ingest(io, &fx.cas, fx.tmp.dir, "src.txt");
        try testing.expectEqual(@as(usize, 0), second.files_hashed);
    }
}

test "ingest memoizes per run and does not store entries for recently modified files" {
    const io = testing.io;
    var fx = try IngestFixture.init("v1");
    defer fx.deinit();
    const st = try fx.currentStat();
    var cache = SourceCache.initEmpty(testing.allocator, @max(st.mtime_ns, st.ctime_ns));
    defer cache.deinit();

    const first = try cache.ingest(io, &fx.cas, fx.tmp.dir, "src.txt");
    try testing.expect(first.digest.eql(Digest.fromBytes("v1")));
    try testing.expect(cache.entries.get("src.txt") == null);
    try testing.expect(!cache.dirty);

    try fx.tmp.dir.writeFile(io, .{ .sub_path = "src.txt", .data = "v2" });
    const second = try cache.ingest(io, &fx.cas, fx.tmp.dir, "src.txt");
    try testing.expect(second.digest.eql(first.digest));

    try testing.expectError(error.FileNotFound, cache.ingest(io, &fx.cas, fx.tmp.dir, "nope.txt"));
}

test "ingest does not memoize a failed stat, so a file created later in the run is ingested" {
    const io = testing.io;
    var fx = try IngestFixture.init("present");
    defer fx.deinit();
    var cache = try fx.laterCache();
    defer cache.deinit();

    try testing.expectError(error.FileNotFound, cache.ingest(io, &fx.cas, fx.tmp.dir, "late.txt"));
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "late.txt", .data = "late" });
    const got = try cache.ingest(io, &fx.cas, fx.tmp.dir, "late.txt");
    try testing.expect(got.digest.eql(Digest.fromBytes("late")));
    try testing.expectEqual(@as(u32, 1), cache.ingested.count());
}

test "ingest owns the memoized path and drops a cached entry once the file is racy again" {
    const io = testing.io;
    const Case = enum { new_path, cached_entry_now_racy };
    for (std.enums.values(Case)) |case| {
        var fx = try IngestFixture.init("content");
        defer fx.deinit();
        const st = try fx.currentStat();
        var cache = try fx.laterCache();
        defer cache.deinit();
        if (case == .cached_entry_now_racy) {
            try fx.seed(&cache, st, Digest.fromBytes("content"), cache.now_ns - s_ns);
            cache.now_ns = @max(st.mtime_ns, st.ctime_ns);
        }

        const borrowed = try testing.allocator.dupe(u8, "src.txt");
        const first = cache.ingest(io, &fx.cas, fx.tmp.dir, borrowed);
        testing.allocator.free(borrowed);
        const got = try first;
        const hashed = cache.files_hashed;

        const again = try cache.ingest(io, &fx.cas, fx.tmp.dir, "src.txt");
        try testing.expect(again.digest.eql(got.digest));
        try testing.expectEqual(hashed, cache.files_hashed);
        try testing.expectEqual(@as(u32, 1), cache.ingested.count());
        switch (case) {
            .new_path => try testing.expect(cache.entries.get("src.txt") != null),
            .cached_entry_now_racy => {
                try testing.expect(cache.entries.get("src.txt") == null);
                try testing.expect(cache.dirty);
            },
        }
    }
}

test "save writes atomically, load restores entries, and a corrupt cache file is ignored" {
    const io = testing.io;
    var fx = try IngestFixture.init("persist me");
    defer fx.deinit();
    const real = Digest.fromBytes("persist me");

    {
        var cache = try fx.laterCache();
        defer cache.deinit();
        _ = try cache.ingest(io, &fx.cas, fx.tmp.dir, "src.txt");
        try testing.expect(cache.dirty);
        try cache.save(io, fx.tmp.dir);
        try testing.expect(!cache.dirty);
    }

    {
        var dir = try fx.tmp.dir.openDir(io, cache_dir, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        var names: usize = 0;
        while (try it.next(io)) |e| {
            try testing.expectEqualStrings(cache_file, e.name);
            names += 1;
        }
        try testing.expectEqual(@as(usize, 1), names);
    }

    {
        var cache = try SourceCache.load(io, testing.allocator, fx.tmp.dir);
        defer cache.deinit();
        try testing.expect(cache.entries.get("src.txt").?.digest.eql(real));
    }

    const path = cache_dir ++ "/" ++ cache_file;
    const bytes = try fx.tmp.dir.readFileAlloc(io, path, testing.allocator, .unlimited);
    defer testing.allocator.free(bytes);
    try fx.tmp.dir.writeFile(io, .{ .sub_path = path, .data = bytes[0 .. bytes.len - 3] });
    {
        var cache = try SourceCache.load(io, testing.allocator, fx.tmp.dir);
        defer cache.deinit();
        try testing.expectEqual(@as(u32, 0), cache.entries.count());
    }
}

test "ingestWithin refuses a source that resolves outside the workspace and keeps links within it" {
    const io = testing.io;
    var fx = try IngestFixture.init("host secret");
    defer fx.deinit();
    try fx.tmp.dir.createDirPath(io, "ws/pkg/sub");
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "ws/pkg/real.txt", .data = "inside" });
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "ws/pkg/sub/nested.txt", .data = "nested" });
    const host_file = try std.fmt.allocPrint(testing.allocator, "{s}/src.txt", .{fx.root});
    defer testing.allocator.free(host_file);
    var ws = try fx.tmp.dir.openDir(io, "ws", .{});
    defer ws.close(io);
    try ws.symLink(io, "../../src.txt", "pkg/relative-leak.txt", .{});
    try ws.symLink(io, host_file, "pkg/absolute-leak.txt", .{});
    try ws.symLink(io, "../..", "pkg/host", .{ .is_directory = true });
    try ws.symLink(io, "real.txt", "pkg/alias.txt", .{});
    try ws.symLink(io, "sub", "pkg/linked", .{ .is_directory = true });
    try ws.symLink(io, "..", "pkg/root", .{ .is_directory = true });

    var cache = SourceCache.initEmpty(testing.allocator, 0);
    defer cache.deinit();

    for ([_][]const u8{
        "pkg/relative-leak.txt",
        "pkg/absolute-leak.txt",
        "pkg/host/src.txt",
        "pkg/../../src.txt",
        "../src.txt",
        host_file,
        "pkg/./real.txt",
    }) |path| {
        try testing.expectError(error.SourceOutsideWorkspace, cache.ingestWithin(io, &fx.cas, ws, path));
    }
    try testing.expect(!fx.cas.contains(io, Digest.fromBytes("host secret")));
    try testing.expectEqual(@as(usize, 0), cache.files_hashed);

    const alias = try cache.ingestWithin(io, &fx.cas, ws, "pkg/alias.txt");
    try testing.expect(alias.digest.eql(Digest.fromBytes("inside")));
    const nested = try cache.ingestWithin(io, &fx.cas, ws, "pkg/linked/nested.txt");
    try testing.expect(nested.digest.eql(Digest.fromBytes("nested")));
    const via_root = try cache.ingestWithin(io, &fx.cas, ws, "pkg/root/pkg/real.txt");
    try testing.expect(via_root.digest.eql(Digest.fromBytes("inside")));

    const unchecked = try cache.ingest(io, &fx.cas, ws, "pkg/relative-leak.txt");
    try testing.expect(unchecked.digest.eql(Digest.fromBytes("host secret")));
    try testing.expectError(error.SourceOutsideWorkspace, cache.ingestWithin(io, &fx.cas, ws, "pkg/relative-leak.txt"));
}

test "prefetchWithin ingests each distinct source once across workers, so ingestWithin reads none again" {
    const io = testing.io;
    var fx = try IngestFixture.init("unused");
    defer fx.deinit();
    try fx.tmp.dir.createDirPath(io, "ws/a/b");
    var ws = try fx.tmp.dir.openDir(io, "ws", .{});
    defer ws.close(io);

    var paths: [48][]const u8 = undefined;
    var bufs: [48][32]u8 = undefined;
    for (&paths, &bufs, 0..) |*p, *buf, i| {
        p.* = try std.fmt.bufPrint(buf, "{s}/f{d}.txt", .{ if (i % 2 == 0) "a" else "a/b", i });
        try ws.writeFile(io, .{ .sub_path = p.*, .data = p.* });
    }
    var cache = SourceCache.initEmpty(testing.allocator, 0);
    defer cache.deinit();

    try cache.prefetchWithin(io, &fx.cas, ws, &(paths ++ paths), 4);
    try testing.expectEqual(paths.len, cache.files_hashed);
    for (paths) |p| try testing.expect(fx.cas.contains(io, Digest.fromBytes(p)));

    try fx.tmp.dir.deleteTree(io, "ws/a");
    for (paths) |p| {
        const got = try cache.ingestWithin(io, &fx.cas, ws, p);
        try testing.expect(got.digest.eql(Digest.fromBytes(p)));
    }
    try testing.expectEqual(paths.len, cache.files_hashed);
}

test "prefetchWithin leaves missing and escaping sources to ingestWithin, without reading outside the workspace" {
    const io = testing.io;
    var fx = try IngestFixture.init("host secret");
    defer fx.deinit();
    try fx.tmp.dir.createDirPath(io, "ws/pkg");
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "ws/pkg/real.txt", .data = "inside" });
    var ws = try fx.tmp.dir.openDir(io, "ws", .{});
    defer ws.close(io);
    try ws.symLink(io, "../../src.txt", "pkg/leak.txt", .{});
    try ws.symLink(io, "../..", "pkg/host", .{ .is_directory = true });

    var cache = SourceCache.initEmpty(testing.allocator, 0);
    defer cache.deinit();
    try cache.prefetchWithin(io, &fx.cas, ws, &.{ "pkg/leak.txt", "pkg/host/src.txt", "../src.txt", "pkg/missing.txt", "pkg/real.txt" }, 4);

    try testing.expect(!fx.cas.contains(io, Digest.fromBytes("host secret")));
    try testing.expectEqual(@as(usize, 1), cache.files_hashed);
    try testing.expectError(error.SourceOutsideWorkspace, cache.ingestWithin(io, &fx.cas, ws, "pkg/leak.txt"));
    try testing.expectError(error.SourceOutsideWorkspace, cache.ingestWithin(io, &fx.cas, ws, "pkg/host/src.txt"));
    try testing.expectError(error.FileNotFound, cache.ingestWithin(io, &fx.cas, ws, "pkg/missing.txt"));

    try ws.writeFile(io, .{ .sub_path = "pkg/missing.txt", .data = "late" });
    const late = try cache.ingestWithin(io, &fx.cas, ws, "pkg/missing.txt");
    try testing.expect(late.digest.eql(Digest.fromBytes("late")));
    try testing.expectEqual(@as(usize, 2), cache.files_hashed);
}
