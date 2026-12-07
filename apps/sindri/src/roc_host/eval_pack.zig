const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const magic = "sindri-eval-pack-v1\n";
pub const file_name = "pack";
pub const max_bytes: usize = 128 * 1024 * 1024;

const record_header_len = 32 + 32 + 8;

pub const Key = [32]u8;

const Stored = struct {
    hash: [32]u8,
    output: []const u8,
};

pub const EvalPack = struct {
    allocator: Allocator,
    data: []u8 = &.{},
    entries: std.AutoArrayHashMapUnmanaged(Key, Stored) = .empty,
    used: std.AutoArrayHashMapUnmanaged(Key, Stored) = .empty,
    owned: std.ArrayList([]u8) = .empty,
    dirty: bool = false,

    pub fn deinit(self: *EvalPack) void {
        for (self.owned.items) |v| self.allocator.free(v);
        self.owned.deinit(self.allocator);
        self.used.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.allocator.free(self.data);
        self.* = undefined;
    }

    pub fn parse(allocator: Allocator, data: []u8) (Allocator.Error || error{CorruptPack})!EvalPack {
        var pack: EvalPack = .{ .allocator = allocator, .data = data };
        errdefer pack.deinit();
        if (!std.mem.startsWith(u8, data, magic)) return error.CorruptPack;
        var pos: usize = magic.len;
        while (pos < data.len) {
            if (data.len - pos < record_header_len) return error.CorruptPack;
            const key = data[pos..][0..32].*;
            const hash = data[pos + 32 ..][0..32].*;
            const len = std.mem.readInt(u64, data[pos + 64 ..][0..8], .little);
            pos += record_header_len;
            if (len > data.len - pos) return error.CorruptPack;
            const n: usize = @intCast(len);
            try pack.entries.put(allocator, key, .{ .hash = hash, .output = data[pos .. pos + n] });
            pos += n;
        }
        return pack;
    }

    pub fn lookup(self: *EvalPack, key: Key) Allocator.Error!?[]const u8 {
        if (self.used.get(key)) |hit| return hit.output;
        const stored = self.entries.get(key) orelse return null;
        var actual: [32]u8 = undefined;
        Sha256.hash(stored.output, &actual, .{});
        if (!std.mem.eql(u8, &actual, &stored.hash)) return null;
        try self.used.put(self.allocator, key, stored);
        return stored.output;
    }

    pub fn add(self: *EvalPack, key: Key, output: []const u8) Allocator.Error!void {
        if (self.used.contains(key)) return;
        try self.owned.ensureUnusedCapacity(self.allocator, 1);
        const copy = try self.allocator.dupe(u8, output);
        errdefer self.allocator.free(copy);
        var hash: [32]u8 = undefined;
        Sha256.hash(copy, &hash, .{});
        try self.used.put(self.allocator, key, .{ .hash = hash, .output = copy });
        self.owned.appendAssumeCapacity(copy);
        self.dirty = true;
    }

    pub fn encode(self: *const EvalPack, w: *Io.Writer, limit: usize) Io.Writer.Error!void {
        try w.writeAll(magic);
        var total: usize = magic.len;
        var it = self.used.iterator();
        while (it.next()) |e| {
            try writeRecord(w, e.key_ptr.*, e.value_ptr.hash, e.value_ptr.output);
            total += record_header_len + e.value_ptr.output.len;
        }
        var old = self.entries.iterator();
        while (old.next()) |e| {
            if (self.used.contains(e.key_ptr.*)) continue;
            const size = record_header_len + e.value_ptr.output.len;
            if (total + size > limit) continue;
            try writeRecord(w, e.key_ptr.*, e.value_ptr.hash, e.value_ptr.output);
            total += size;
        }
    }

    fn writeRecord(w: *Io.Writer, key: Key, hash: [32]u8, output: []const u8) Io.Writer.Error!void {
        try w.writeAll(&key);
        try w.writeAll(&hash);
        var len_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &len_buf, output.len, .little);
        try w.writeAll(&len_buf);
        try w.writeAll(output);
    }
};

pub fn load(io: Io, allocator: Allocator, dir: Io.Dir) Allocator.Error!EvalPack {
    const data = readExact(io, allocator, dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .allocator = allocator },
    };
    return EvalPack.parse(allocator, data) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CorruptPack => return .{ .allocator = allocator },
    };
}

fn readExact(io: Io, allocator: Allocator, dir: Io.Dir) ![]u8 {
    var file = try dir.openFile(io, file_name, .{});
    defer file.close(io);
    const size = (try file.stat(io)).size;
    if (size > max_bytes * 2) return error.FileTooBig;
    const data = try allocator.alloc(u8, @intCast(size));
    errdefer allocator.free(data);
    if (try file.readPositionalAll(io, data, 0) != data.len) return error.EndOfStream;
    return data;
}

pub fn save(io: Io, dir: Io.Dir, pack: *const EvalPack, tmp_name: []const u8) !void {
    if (!pack.dirty) return;
    var file = try dir.createFile(io, tmp_name, .{ .truncate = true });
    var committed = false;
    defer if (!committed) dir.deleteFile(io, tmp_name) catch {};
    {
        defer file.close(io);
        var buf: [64 * 1024]u8 = undefined;
        var fw = file.writer(io, &buf);
        pack.encode(&fw.interface, max_bytes) catch return fw.err.?;
        fw.interface.flush() catch return fw.err.?;
    }
    try Io.Dir.rename(dir, tmp_name, dir, file_name, io);
    committed = true;
}

fn keyOf(byte: u8) Key {
    return @splat(byte);
}

fn encodeAlloc(gpa: Allocator, pack: *const EvalPack, limit: usize) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try pack.encode(&out.writer, limit);
    return out.toOwnedSlice();
}

test "EvalPack round-trips used entries and keeps old ones under the size limit" {
    const gpa = std.testing.allocator;
    var first: EvalPack = .{ .allocator = gpa };
    defer first.deinit();
    try first.add(keyOf(1), "one");
    try first.add(keyOf(2), "two");
    try std.testing.expect(first.dirty);

    var second = try EvalPack.parse(gpa, try encodeAlloc(gpa, &first, max_bytes));
    defer second.deinit();
    try std.testing.expectEqualStrings("two", (try second.lookup(keyOf(2))).?);
    try std.testing.expect(!second.dirty);
    try std.testing.expectEqual(@as(?[]const u8, null), try second.lookup(keyOf(3)));
    try second.add(keyOf(3), "three");
    try std.testing.expect(second.dirty);

    const all = try encodeAlloc(gpa, &second, max_bytes);
    var third = try EvalPack.parse(gpa, all);
    defer third.deinit();
    try std.testing.expectEqual(@as(usize, 3), third.entries.count());
    try std.testing.expectEqualSlices(u8, &keyOf(2), &third.entries.keys()[0]);

    const tight = try encodeAlloc(gpa, &second, magic.len + 2 * record_header_len + "two".len + "three".len);
    var fourth = try EvalPack.parse(gpa, tight);
    defer fourth.deinit();
    try std.testing.expectEqual(@as(usize, 2), fourth.entries.count());
    try std.testing.expect(!fourth.entries.contains(keyOf(1)));
}

test "EvalPack writes hashes that verify for looked-up, added and replaced entries" {
    const gpa = std.testing.allocator;
    var first: EvalPack = .{ .allocator = gpa };
    defer first.deinit();
    try first.add(keyOf(1), "kept");
    try first.add(keyOf(2), "stale");
    const original = try encodeAlloc(gpa, &first, max_bytes);
    defer gpa.free(original);

    var second = try EvalPack.parse(gpa, try gpa.dupe(u8, original));
    defer second.deinit();
    try std.testing.expectEqualStrings("kept", (try second.lookup(keyOf(1))).?);
    try second.add(keyOf(2), "fresh");
    try second.add(keyOf(3), "new");
    const reencoded = try encodeAlloc(gpa, &second, max_bytes);
    defer gpa.free(reencoded);
    const kept_record_len = record_header_len + "kept".len;
    try std.testing.expectEqualSlices(u8, original[0 .. magic.len + kept_record_len], reencoded[0 .. magic.len + kept_record_len]);

    var third = try EvalPack.parse(gpa, try gpa.dupe(u8, reencoded));
    defer third.deinit();
    try std.testing.expectEqualStrings("kept", (try third.lookup(keyOf(1))).?);
    try std.testing.expectEqualStrings("fresh", (try third.lookup(keyOf(2))).?);
    try std.testing.expectEqualStrings("new", (try third.lookup(keyOf(3))).?);
}

test "EvalPack rejects bad framing and ignores an entry whose output was altered" {
    const gpa = std.testing.allocator;
    var pack: EvalPack = .{ .allocator = gpa };
    defer pack.deinit();
    try pack.add(keyOf(7), "payload");
    const bytes = try encodeAlloc(gpa, &pack, max_bytes);

    try std.testing.expectError(error.CorruptPack, EvalPack.parse(gpa, try gpa.dupe(u8, bytes[0 .. bytes.len - 1])));
    try std.testing.expectError(error.CorruptPack, EvalPack.parse(gpa, try gpa.dupe(u8, "not a pack")));

    bytes[bytes.len - 1] ^= 0xff;
    var altered = try EvalPack.parse(gpa, bytes);
    defer altered.deinit();
    try std.testing.expectEqual(@as(?[]const u8, null), try altered.lookup(keyOf(7)));
}

test "load ignores a missing or corrupt pack and save writes only when dirty" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var empty = try load(io, gpa, tmp.dir);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.entries.count());
    try save(io, tmp.dir, &empty, "pack.tmp");
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, file_name, .{}));

    try empty.add(keyOf(9), "nine");
    try save(io, tmp.dir, &empty, "pack.tmp");
    var loaded = try load(io, gpa, tmp.dir);
    defer loaded.deinit();
    try std.testing.expectEqualStrings("nine", (try loaded.lookup(keyOf(9))).?);

    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = magic ++ "short" });
    var corrupt = try load(io, gpa, tmp.dir);
    defer corrupt.deinit();
    try std.testing.expectEqual(@as(usize, 0), corrupt.entries.count());
}
