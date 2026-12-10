const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const digest_mod = @import("digest.zig");
const store_dir_mod = @import("store_dir.zig");

pub const Digest = digest_mod.Digest;

var global_tmp_counter: std.atomic.Value(u64) = .init(0);

pub const LocalCas = struct {
    allocator: Allocator,
    store_path: []u8,
    blobs_dir: Io.Dir,
    tmp_dir: Io.Dir,
    store_lock: Io.File,

    pub fn init(io: Io, allocator: Allocator, monorepo_root: []const u8) !LocalCas {
        const store = try Io.Dir.path.join(allocator, &.{ monorepo_root, ".sindri" });
        defer allocator.free(store);
        return open(io, allocator, store);
    }

    pub fn openFor(io: Io, allocator: Allocator, monorepo_root: []const u8, store_root: ?[]const u8) !LocalCas {
        return if (store_root) |s| open(io, allocator, s) else init(io, allocator, monorepo_root);
    }

    pub fn open(io: Io, allocator: Allocator, store_path: []const u8) !LocalCas {
        const store_copy = try allocator.dupe(u8, store_path);
        errdefer allocator.free(store_copy);

        try Io.Dir.cwd().createDirPath(io, store_path);
        var store_dir = try Io.Dir.openDirAbsolute(io, store_path, .{});
        defer store_dir.close(io);

        const store_lock = try store_dir_mod.lock(io, store_dir, .shared);
        errdefer store_lock.close(io);

        try store_dir.createDirPath(io, "cas/blobs");
        try store_dir.createDirPath(io, "cas/tmp");

        var blobs_dir = try store_dir.openDir(io, "cas/blobs", .{ .iterate = true });
        errdefer blobs_dir.close(io);

        const tmp_dir = try store_dir.openDir(io, "cas/tmp", .{ .iterate = true });

        return .{
            .allocator = allocator,
            .store_path = store_copy,
            .store_lock = store_lock,
            .blobs_dir = blobs_dir,
            .tmp_dir = tmp_dir,
        };
    }

    pub fn deinit(self: *LocalCas, io: Io) void {
        self.blobs_dir.close(io);
        self.tmp_dir.close(io);
        self.store_lock.close(io);
        self.allocator.free(self.store_path);
        self.* = undefined;
    }

    pub fn nextTempName(prefix: []const u8, buf: []u8) []const u8 {
        return formatTempName(prefix, buf) catch unreachable;
    }

    fn formatTempName(prefix: []const u8, buf: []u8) error{NoSpaceLeft}![]const u8 {
        const id = global_tmp_counter.fetchAdd(1, .monotonic);
        const pid: i32 = if (@import("builtin").os.tag != .windows and @import("builtin").os.tag != .wasi)
            std.c.getpid()
        else
            0;
        return std.fmt.bufPrint(buf, "{s}-{d}-{d}", .{ prefix, pid, id });
    }

    pub const AtomicWriteOptions = struct {
        exclusive: bool = false,
    };

    pub fn writeFileAtomic(
        io: Io,
        tmp_dir: Io.Dir,
        tmp_prefix: []const u8,
        dest_dir: Io.Dir,
        dest_path: []const u8,
        data: []const u8,
        opts: AtomicWriteOptions,
    ) !void {
        var name_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const tmp_name = formatTempName(tmp_prefix, &name_buf) catch return error.NameTooLong;
        var file = try tmp_dir.createFile(io, tmp_name, .{ .exclusive = opts.exclusive });
        errdefer tmp_dir.deleteFile(io, tmp_name) catch {};
        {
            defer file.close(io);
            try file.writeStreamingAll(io, data);
        }
        try Io.Dir.rename(tmp_dir, tmp_name, dest_dir, dest_path, io);
    }

    pub fn contains(self: *const LocalCas, io: Io, digest: Digest) bool {
        const hex = digest.toHex();
        const st = self.blobs_dir.statFile(io, &hex, .{}) catch return false;
        return st.kind == .file and st.size == digest.size_bytes;
    }

    pub fn statHash(self: *const LocalCas, io: Io, hash: [32]u8) ?Digest {
        const hex = Digest.hashToHex(hash);
        const st = self.blobs_dir.statFile(io, &hex, .{}) catch return null;
        if (st.kind != .file) return null;
        return .{
            .hash = hash,
            .size_bytes = st.size,
        };
    }

    pub fn putBytes(self: *LocalCas, io: Io, bytes: []const u8) !Digest {
        const digest = Digest.fromBytes(bytes);
        try self.putBytesWithDigest(io, bytes, digest);
        return digest;
    }

    pub fn putBytesWithDigest(self: *LocalCas, io: Io, bytes: []const u8, digest: Digest) !void {
        if (self.contains(io, digest)) return;
        try self.writeBlob(io, bytes, digest);
    }

    fn writeBlob(self: *LocalCas, io: Io, bytes: []const u8, digest: Digest) !void {
        const hex = digest.toHex();
        try writeFileAtomic(io, self.tmp_dir, "blob", self.blobs_dir, &hex, bytes, .{});
    }

    pub const small_file_limit = 64 * 1024;

    pub fn putFile(self: *LocalCas, io: Io, dir: Io.Dir, sub_path: []const u8) !Digest {
        var src = try dir.openFile(io, sub_path, .{});
        defer src.close(io);
        return self.putReadFile(io, src);
    }

    pub fn putReadFile(self: *LocalCas, io: Io, src: Io.File) !Digest {
        var chunk: [small_file_limit + 1]u8 = undefined;
        const first = try src.readPositionalAll(io, &chunk, 0);
        if (first <= small_file_limit) {
            return self.putBytes(io, chunk[0..first]);
        }

        const digest = try hashOpenFile(io, src, &chunk);
        if (self.contains(io, digest)) return digest;

        var tmp_name_buf: [64]u8 = undefined;
        const tmp_name = nextTempName("file", &tmp_name_buf);

        var tmp_file = try self.tmp_dir.createFile(io, tmp_name, .{ .truncate = true });
        var cleanup_tmp = true;
        defer if (cleanup_tmp) self.tmp_dir.deleteFile(io, tmp_name) catch {};

        var hasher = Sha256.init(.{});
        var total_bytes: u64 = 0;
        {
            defer tmp_file.close(io);
            while (true) {
                const n = try src.readPositional(io, &.{&chunk}, total_bytes);
                if (n == 0) break;
                hasher.update(chunk[0..n]);
                try tmp_file.writePositionalAll(io, chunk[0..n], total_bytes);
                total_bytes += n;
            }
        }

        var hash: [32]u8 = undefined;
        hasher.final(&hash);
        const copied: Digest = .{ .hash = hash, .size_bytes = total_bytes };
        if (!copied.eql(digest)) return error.FileChangedDuringIngest;

        const hex = digest.toHex();
        try Io.Dir.rename(self.tmp_dir, tmp_name, self.blobs_dir, &hex, io);
        cleanup_tmp = false;
        return digest;
    }

    pub fn putOpenFile(self: *LocalCas, io: Io, file: Io.File, digest: Digest) !void {
        if (self.contains(io, digest)) return;

        var tmp_name_buf: [64]u8 = undefined;
        const tmp_name = nextTempName("file", &tmp_name_buf);
        var tmp_file = try self.tmp_dir.createFile(io, tmp_name, .{ .truncate = true });
        var cleanup_tmp = true;
        defer if (cleanup_tmp) self.tmp_dir.deleteFile(io, tmp_name) catch {};
        {
            defer tmp_file.close(io);
            var chunk: [small_file_limit]u8 = undefined;
            var off: u64 = 0;
            while (off < digest.size_bytes) {
                const want: usize = @intCast(@min(chunk.len, digest.size_bytes - off));
                const n = try file.readPositional(io, &.{chunk[0..want]}, off);
                if (n == 0) return error.FileChangedDuringIngest;
                try tmp_file.writePositionalAll(io, chunk[0..n], off);
                off += n;
            }
        }
        const hex = digest.toHex();
        try Io.Dir.rename(self.tmp_dir, tmp_name, self.blobs_dir, &hex, io);
        cleanup_tmp = false;
    }

    pub fn commitTempFile(self: *LocalCas, io: Io, tmp_name: []const u8, digest: Digest) !void {
        if (self.contains(io, digest)) {
            self.tmp_dir.deleteFile(io, tmp_name) catch {};
            return;
        }
        const hex = digest.toHex();
        try Io.Dir.rename(self.tmp_dir, tmp_name, self.blobs_dir, &hex, io);
    }

    pub fn openBlob(self: *const LocalCas, io: Io, digest: Digest) !Io.File {
        const hex = digest.toHex();
        const file = self.blobs_dir.openFile(io, &hex, .{}) catch |err| switch (err) {
            error.FileNotFound => return error.BlobNotFound,
            else => return err,
        };
        errdefer file.close(io);
        if ((try file.length(io)) != digest.size_bytes) return error.BlobNotFound;
        return file;
    }

    pub fn evict(self: *const LocalCas, io: Io, digest: Digest) void {
        const hex = digest.toHex();
        self.blobs_dir.deleteFile(io, &hex) catch {};
    }

    pub fn getBytes(self: *const LocalCas, io: Io, allocator: Allocator, digest: Digest) ![]u8 {
        const bytes = try self.getBytesByHash(io, allocator, digest.hash);
        errdefer allocator.free(bytes);
        if (bytes.len != digest.size_bytes) return error.CorruptBlob;
        return bytes;
    }

    pub fn getBytesByHash(self: *const LocalCas, io: Io, allocator: Allocator, hash: [32]u8) ![]u8 {
        const hex = Digest.hashToHex(hash);
        const bytes = self.blobs_dir.readFileAlloc(io, &hex, allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return error.BlobNotFound,
            else => return err,
        };
        errdefer allocator.free(bytes);

        const actual = Digest.fromBytes(bytes);
        if (!Digest.hashEql(actual.hash, hash)) return error.CorruptBlob;
        return bytes;
    }

    pub fn blobCount(self: *const LocalCas, io: Io) !usize {
        var count: usize = 0;
        var it = self.blobs_dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind == .file) count += 1;
        }
        return count;
    }

    pub fn tmpCount(self: *const LocalCas, io: Io) !usize {
        var count: usize = 0;
        var it = self.tmp_dir.iterate();
        while (try it.next(io)) |_| {
            count += 1;
        }
        return count;
    }
};

pub fn hashFile(io: Io, dir: Io.Dir, sub_path: []const u8) !Digest {
    var file = try dir.openFile(io, sub_path, .{});
    defer file.close(io);
    var chunk: [16 * 1024]u8 = undefined;
    return hashOpenFile(io, file, &chunk);
}

fn hashOpenFile(io: Io, file: Io.File, chunk: []u8) !Digest {
    var hasher = Sha256.init(.{});
    var total_bytes: u64 = 0;
    while (true) {
        const n = try file.readPositional(io, &.{chunk}, total_bytes);
        if (n == 0) break;
        hasher.update(chunk[0..n]);
        total_bytes += n;
    }

    var hash: [32]u8 = undefined;
    hasher.final(&hash);
    return .{
        .hash = hash,
        .size_bytes = total_bytes,
    };
}

test "LocalCas atomic putBytes, getBytes, deduplication, and clean tmp dir" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    const payload = "hermetic build artifact content";
    const expected = Digest.fromBytes(payload);
    try std.testing.expect(!cas.contains(io, expected));

    const d1 = try cas.putBytes(io, payload);
    try std.testing.expect(d1.eql(expected));
    try std.testing.expect(cas.contains(io, d1));
    try std.testing.expectEqual(@as(usize, 1), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    const d2 = try cas.putBytes(io, payload);
    try std.testing.expect(d2.eql(d1));
    try std.testing.expectEqual(@as(usize, 1), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    const fetched = try cas.getBytes(io, gpa, d1);
    defer gpa.free(fetched);
    try std.testing.expectEqualStrings(payload, fetched);

    const missing = Digest.fromBytes("not stored");
    try std.testing.expectError(error.BlobNotFound, cas.getBytes(io, gpa, missing));
}

test "LocalCas putBytesWithDigest stores a readable blob once under the given digest" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    const payload = "serialized directory blob";
    const digest = Digest.fromBytes(payload);
    try cas.putBytesWithDigest(io, payload, digest);
    try std.testing.expect(cas.contains(io, digest));
    try std.testing.expectEqual(@as(usize, 1), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    const hex = digest.toHex();
    const before = try cas.blobs_dir.statFile(io, &hex, .{});
    try cas.putBytesWithDigest(io, payload, digest);
    const after = try cas.blobs_dir.statFile(io, &hex, .{});
    try std.testing.expectEqual(before.inode, after.inode);
    try std.testing.expectEqual(@as(usize, 1), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    try std.testing.expect((try cas.putBytes(io, payload)).eql(digest));
    try std.testing.expectEqual(@as(usize, 1), try cas.blobCount(io));

    const fetched = try cas.getBytes(io, gpa, digest);
    defer gpa.free(fetched);
    try std.testing.expectEqualStrings(payload, fetched);
}

test "LocalCas putFile streams and deduplicates against putBytes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const content = "file payload stored via streaming putFile\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "input.txt", .data = content });

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    const d_file = try cas.putFile(io, tmp.dir, "input.txt");
    try std.testing.expect(d_file.eql(Digest.fromBytes(content)));
    try std.testing.expectEqual(@as(usize, 1), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    const d_file2 = try cas.putFile(io, tmp.dir, "input.txt");
    try std.testing.expect(d_file2.eql(d_file));
    try std.testing.expectEqual(@as(usize, 1), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    const fetched = try cas.getBytes(io, gpa, d_file);
    defer gpa.free(fetched);
    try std.testing.expectEqualStrings(content, fetched);
}

test "LocalCas putFile on an already-stored blob leaves the blob untouched and creates no temp file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const large = try gpa.alloc(u8, LocalCas.small_file_limit * 3 + 17);
    defer gpa.free(large);
    for (large, 0..) |*b, i| b.* = @truncate(i *% 31);
    try tmp.dir.writeFile(io, .{ .sub_path = "small.txt", .data = "small source\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "large.bin", .data = large });

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    for ([_][]const u8{ "small.txt", "large.bin" }) |name| {
        const expected = try hashFile(io, tmp.dir, name);
        const d1 = try cas.putFile(io, tmp.dir, name);
        try std.testing.expect(d1.eql(expected));
        try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

        const hex = d1.toHex();
        const before = try cas.blobs_dir.statFile(io, &hex, .{});

        const d2 = try cas.putFile(io, tmp.dir, name);
        try std.testing.expect(d2.eql(d1));
        const after = try cas.blobs_dir.statFile(io, &hex, .{});
        try std.testing.expectEqual(before.inode, after.inode);
        try std.testing.expectEqual(before.mtime.nanoseconds, after.mtime.nanoseconds);
        try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

        const fetched = try cas.getBytes(io, gpa, d1);
        defer gpa.free(fetched);
        try std.testing.expectEqual(d1.size_bytes, fetched.len);
    }
    try std.testing.expectEqual(@as(usize, 2), try cas.blobCount(io));
}

test "LocalCas putFile stores empty, limit-sized and just-over-limit files intact" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    for ([_]usize{ 0, LocalCas.small_file_limit, LocalCas.small_file_limit + 1 }) |len| {
        const data = try gpa.alloc(u8, len);
        defer gpa.free(data);
        for (data, 0..) |*b, i| b.* = @truncate(i *% 7 +% len);
        try tmp.dir.writeFile(io, .{ .sub_path = "f.bin", .data = data });

        const d = try cas.putFile(io, tmp.dir, "f.bin");
        try std.testing.expect(d.eql(Digest.fromBytes(data)));
        const fetched = try cas.getBytes(io, gpa, d);
        defer gpa.free(fetched);
        try std.testing.expectEqualSlices(u8, data, fetched);
    }
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));
}

fn countEntries(io: Io, dir: Io.Dir) !usize {
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |_| count += 1;
    return count;
}

test "writeFileAtomic replaces the destination and leaves no temp file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "scratch");
    var scratch = try tmp.dir.openDir(io, "scratch", .{ .iterate = true });
    defer scratch.close(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "out.txt", .data = "old content that is longer" });

    try LocalCas.writeFileAtomic(io, scratch, "w", tmp.dir, "out.txt", "new", .{});

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("new", try tmp.dir.readFile(io, "out.txt", &buf));
    try std.testing.expectEqual(@as(usize, 0), try countEntries(io, scratch));
}

test "writeFileAtomic deletes the temp file when the rename fails" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "scratch");
    var scratch = try tmp.dir.openDir(io, "scratch", .{ .iterate = true });
    defer scratch.close(io);
    try tmp.dir.createDirPath(io, "out/occupied");

    try std.testing.expect(std.meta.isError(LocalCas.writeFileAtomic(io, scratch, "w", tmp.dir, "out", "data", .{})));

    try std.testing.expectEqual(@as(usize, 0), try countEntries(io, scratch));
    try std.testing.expectEqual(Io.File.Kind.directory, (try tmp.dir.statFile(io, "out", .{})).kind);
}

test "writeFileAtomic in exclusive mode refuses an existing temp name and keeps it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var probe_buf: [64]u8 = undefined;
    const probe = LocalCas.nextTempName("x", &probe_buf);
    const last_dash = std.mem.findScalarLast(u8, probe, '-').?;
    const counter = try std.fmt.parseInt(u64, probe[last_dash + 1 ..], 10);
    var next_buf: [64]u8 = undefined;
    const next = try std.fmt.bufPrint(&next_buf, "w{s}-{d}", .{ probe[1..last_dash], counter + 1 });
    try tmp.dir.writeFile(io, .{ .sub_path = next, .data = "foreign" });

    try std.testing.expectError(error.PathAlreadyExists, LocalCas.writeFileAtomic(io, tmp.dir, "w", tmp.dir, "out", "data", .{ .exclusive = true }));

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("foreign", try tmp.dir.readFile(io, next, &buf));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "out", .{}));
}
