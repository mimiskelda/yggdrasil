const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const source_cache = @import("../cas/source_cache.zig");
const LocalCas = @import("../cas/local_cas.zig").LocalCas;

const Digest = source_cache.Digest;
const Entry = source_cache.Entry;
const StatKey = source_cache.StatKey;

pub const cache_file = "out-stat";

pub const Check = enum { keep, verify, write };

pub fn check(entry: ?Entry, current: ?StatKey, want: Digest, now_ns: i96) Check {
    const st = current orelse return .write;
    if (st.size != want.size_bytes) return .write;
    if (entry) |e| {
        if (e.digest.eql(want) and source_cache.entryUsable(e, st, now_ns)) return .keep;
    }
    return .verify;
}

pub fn executableMatches(mode: std.posix.mode_t, is_executable: bool) bool {
    if (!Io.File.Permissions.has_executable_bit) return true;
    return (mode & 0o100 != 0) == is_executable;
}

pub const OutStat = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    entries: source_cache.EntryMap = .empty,
    now_ns: i96,
    dirty: bool = false,
    verified: usize = 0,
    kept: usize = 0,

    pub fn initEmpty(gpa: Allocator, now_ns: i96) OutStat {
        return .{ .gpa = gpa, .arena = .init(gpa), .now_ns = now_ns };
    }

    pub fn load(io: Io, gpa: Allocator, ws_dir: Io.Dir) Allocator.Error!OutStat {
        var self = initEmpty(gpa, Io.Timestamp.now(io, .real).nanoseconds);
        errdefer self.deinit();
        const bytes = ws_dir.readFileAlloc(io, source_cache.cache_dir ++ "/" ++ cache_file, gpa, .limited(1 << 30)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self,
        };
        defer gpa.free(bytes);
        self.entries = source_cache.parse(gpa, self.arena.allocator(), bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCacheFile => .empty,
        };
        return self;
    }

    pub fn deinit(self: *OutStat) void {
        self.entries.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn isCurrent(self: *OutStat, io: Io, out_dir: Io.Dir, rel_path: []const u8, want: Digest, is_executable: bool) !bool {
        const st = out_dir.statFile(io, rel_path, .{ .follow_symlinks = false }) catch {
            self.forget(rel_path);
            return false;
        };
        const current: ?StatKey = if (st.kind == .file and executableMatches(st.permissions.toMode(), is_executable))
            StatKey.fromStat(st)
        else
            null;
        switch (check(self.entries.get(rel_path), current, want, self.now_ns)) {
            .keep => {
                self.kept += 1;
                return true;
            },
            .write => {
                self.forget(rel_path);
                return false;
            },
            .verify => {
                self.verified += 1;
                const key = current.?;
                if (!(try hashMatches(io, out_dir, rel_path, want))) {
                    self.forget(rel_path);
                    return false;
                }
                const after = StatKey.fromStat(try out_dir.statFile(io, rel_path, .{ .follow_symlinks = false }));
                if (after.eql(key) and source_cache.isTrustworthy(key, self.now_ns)) {
                    try self.remember(rel_path, .{ .stat = key, .digest = want, .recorded_ns = self.now_ns });
                } else self.forget(rel_path);
                self.kept += 1;
                return true;
            },
        }
    }

    fn remember(self: *OutStat, rel_path: []const u8, entry: Entry) !void {
        const gop = try self.entries.getOrPut(self.gpa, rel_path);
        if (!gop.found_existing) gop.key_ptr.* = try self.arena.allocator().dupe(u8, rel_path);
        gop.value_ptr.* = entry;
        self.dirty = true;
    }

    fn forget(self: *OutStat, rel_path: []const u8) void {
        if (self.entries.remove(rel_path)) self.dirty = true;
    }

    pub fn save(self: *OutStat, io: Io, ws_dir: Io.Dir) !void {
        if (!self.dirty) return;
        const bytes = try source_cache.serialize(self.gpa, &self.entries);
        defer self.gpa.free(bytes);
        try ws_dir.createDirPath(io, source_cache.cache_dir);
        var dir = try ws_dir.openDir(io, source_cache.cache_dir, .{});
        defer dir.close(io);
        try LocalCas.writeFileAtomic(io, dir, "." ++ cache_file ++ ".tmp", dir, cache_file, bytes, .{});
        self.dirty = false;
    }
};

fn hashMatches(io: Io, dir: Io.Dir, rel_path: []const u8, want: Digest) !bool {
    var file = dir.openFile(io, rel_path, .{}) catch return false;
    defer file.close(io);
    var hasher = Sha256.init(.{});
    var chunk: [64 * 1024]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        const n = file.readPositional(io, &.{&chunk}, total) catch return false;
        if (n == 0) break;
        hasher.update(chunk[0..n]);
        total += n;
        if (total > want.size_bytes) return false;
    }
    var hash: [32]u8 = undefined;
    hasher.final(&hash);
    return total == want.size_bytes and Digest.hashEql(hash, want.hash);
}

const testing = std.testing;
const s_ns: i96 = std.time.ns_per_s;

fn digestOf(bytes: []const u8) Digest {
    return Digest.fromBytes(bytes);
}

test "check keeps a trusted matching entry, verifies anything else of the right size, and writes the rest" {
    const want = digestOf("hello");
    const now: i96 = 100 * s_ns;
    const old: StatKey = .{ .size = 5, .mtime_ns = 10 * s_ns, .ctime_ns = 10 * s_ns, .inode = 7 };
    const trusted: Entry = .{ .stat = old, .digest = want, .recorded_ns = 50 * s_ns };

    try testing.expectEqual(Check.keep, check(trusted, old, want, now));
    try testing.expectEqual(Check.write, check(trusted, null, want, now));

    var other_inode = old;
    other_inode.inode = 8;
    try testing.expectEqual(Check.verify, check(trusted, other_inode, want, now));

    try testing.expectEqual(Check.verify, check(null, old, want, now));

    var racy = trusted;
    racy.recorded_ns = old.mtime_ns;
    try testing.expectEqual(Check.verify, check(racy, old, want, now));

    var stale = trusted;
    stale.digest = digestOf("world");
    try testing.expectEqual(Check.verify, check(stale, old, want, now));

    var resized = old;
    resized.size = 6;
    try testing.expectEqual(Check.write, check(trusted, resized, want, now));
}

test "executableMatches compares only the owner execute bit" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    try testing.expect(executableMatches(0o755, true));
    try testing.expect(executableMatches(0o700, true));
    try testing.expect(!executableMatches(0o644, true));
    try testing.expect(executableMatches(0o600, false));
    try testing.expect(!executableMatches(0o744, false));
}

test "isCurrent keeps an unchanged file, rewrites an edited one, and trusts its stat only once it is old enough" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "hello" });
    const want = digestOf("hello");
    const st = try tmp.dir.statFile(io, "a.txt", .{});

    var fresh = OutStat.initEmpty(gpa, st.mtime.nanoseconds);
    defer fresh.deinit();
    try testing.expect(try fresh.isCurrent(io, tmp.dir, "a.txt", want, false));
    try testing.expectEqual(@as(usize, 1), fresh.verified);
    try testing.expectEqual(@as(usize, 0), fresh.entries.count());

    var later = OutStat.initEmpty(gpa, st.mtime.nanoseconds + 10 * s_ns);
    defer later.deinit();
    try testing.expect(try later.isCurrent(io, tmp.dir, "a.txt", want, false));
    try testing.expect(try later.isCurrent(io, tmp.dir, "a.txt", want, false));
    try testing.expectEqual(@as(usize, 1), later.verified);
    try testing.expectEqual(@as(usize, 2), later.kept);

    try testing.expect(!(try later.isCurrent(io, tmp.dir, "a.txt", digestOf("world"), false)));
    try testing.expectEqual(@as(usize, 0), later.entries.count());

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "jello" });
    try testing.expect(!(try later.isCurrent(io, tmp.dir, "a.txt", want, false)));
    try testing.expect(!(try later.isCurrent(io, tmp.dir, "missing.txt", want, false)));
    if (Io.File.Permissions.has_executable_bit) {
        try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "hello" });
        try testing.expect(!(try later.isCurrent(io, tmp.dir, "a.txt", want, true)));
    }
}

test "save and load round-trip the trusted entries" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sindri-out");
    var out = try tmp.dir.openDir(io, "sindri-out", .{});
    defer out.close(io);
    try out.writeFile(io, .{ .sub_path = "a.txt", .data = "hello" });
    const st = try out.statFile(io, "a.txt", .{});

    var first = OutStat.initEmpty(gpa, st.mtime.nanoseconds + 10 * s_ns);
    defer first.deinit();
    try testing.expect(try first.isCurrent(io, out, "a.txt", digestOf("hello"), false));
    try first.save(io, tmp.dir);

    var second = try OutStat.load(io, gpa, tmp.dir);
    defer second.deinit();
    second.now_ns = first.now_ns;
    try testing.expect(try second.isCurrent(io, out, "a.txt", digestOf("hello"), false));
    try testing.expectEqual(@as(usize, 0), second.verified);
}
