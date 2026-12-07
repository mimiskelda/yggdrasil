const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const digest_mod = @import("digest.zig");
const local_cas = @import("local_cas.zig");

pub const Digest = digest_mod.Digest;
pub const LocalCas = local_cas.LocalCas;

pub const MerkleError = error{
    InvalidPath,
    DuplicatePath,
    PathConflict,
    InvalidDirectoryBlob,
} || Allocator.Error;

pub const FileNode = struct {
    name: []const u8,
    digest: Digest,
    is_executable: bool = false,
};

pub const DirectoryEntry = struct {
    name: []const u8,
    digest: Digest,
};

pub const DirectoryNode = struct {
    files: []const FileNode,
    directories: []const DirectoryEntry,
};

pub const TreeEntry = struct {
    path: []const u8,
    digest: Digest,
    is_executable: bool = false,
};

pub const SerializedBlob = struct {
    digest: Digest,
    bytes: []const u8,
};

pub const BuiltTree = struct {
    arena: std.heap.ArenaAllocator,
    root_digest: Digest,
    blobs: []const SerializedBlob,

    pub fn deinit(self: *BuiltTree) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn storeInto(self: *const BuiltTree, io: Io, cas: *LocalCas) !Digest {
        for (self.blobs) |blob| {
            try cas.putBytesWithDigest(io, blob.bytes, blob.digest);
        }
        return self.root_digest;
    }
};

const magic = "SMRK\x01";

pub fn serializeDirectoryNode(allocator: Allocator, node: DirectoryNode) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, magic);
    try appendU32Le(&out, allocator, @intCast(node.files.len));
    for (node.files) |f| {
        try appendU32Le(&out, allocator, @intCast(f.name.len));
        try out.appendSlice(allocator, f.name);
        try out.appendSlice(allocator, &f.digest.hash);
        try appendU64Le(&out, allocator, f.digest.size_bytes);
        try out.append(allocator, if (f.is_executable) 1 else 0);
    }

    try appendU32Le(&out, allocator, @intCast(node.directories.len));
    for (node.directories) |d| {
        try appendU32Le(&out, allocator, @intCast(d.name.len));
        try out.appendSlice(allocator, d.name);
        try out.appendSlice(allocator, &d.digest.hash);
        try appendU64Le(&out, allocator, d.digest.size_bytes);
    }

    return try out.toOwnedSlice(allocator);
}

const min_file_entry_len = 4 + 32 + 8 + 1;
const min_dir_entry_len = 4 + 32 + 8;

pub fn deserializeDirectoryNode(allocator: Allocator, bytes: []const u8) MerkleError!DirectoryNode {
    if (bytes.len < magic.len or !std.mem.eql(u8, bytes[0..magic.len], magic)) {
        return error.InvalidDirectoryBlob;
    }
    var pos: usize = magic.len;

    const file_count = try readU32Le(bytes, &pos);
    if (file_count > (bytes.len - pos) / min_file_entry_len) return error.InvalidDirectoryBlob;
    const files = try allocator.alloc(FileNode, file_count);
    errdefer allocator.free(files);

    for (files) |*f| {
        const name_len = try readU32Le(bytes, &pos);
        const name = try readSlice(bytes, &pos, name_len);
        const hash_slice = try readSlice(bytes, &pos, 32);
        var hash: [32]u8 = undefined;
        @memcpy(&hash, hash_slice);
        const size_bytes = try readU64Le(bytes, &pos);
        const exec_byte = (try readSlice(bytes, &pos, 1))[0];
        if (exec_byte > 1) return error.InvalidDirectoryBlob;
        f.* = .{
            .name = name,
            .digest = .{ .hash = hash, .size_bytes = size_bytes },
            .is_executable = exec_byte == 1,
        };
    }

    const dir_count = try readU32Le(bytes, &pos);
    if (dir_count > (bytes.len - pos) / min_dir_entry_len) return error.InvalidDirectoryBlob;
    const dirs = try allocator.alloc(DirectoryEntry, dir_count);
    errdefer allocator.free(dirs);

    for (dirs) |*d| {
        const name_len = try readU32Le(bytes, &pos);
        const name = try readSlice(bytes, &pos, name_len);
        const hash_slice = try readSlice(bytes, &pos, 32);
        var hash: [32]u8 = undefined;
        @memcpy(&hash, hash_slice);
        const size_bytes = try readU64Le(bytes, &pos);
        d.* = .{
            .name = name,
            .digest = .{ .hash = hash, .size_bytes = size_bytes },
        };
    }

    if (pos != bytes.len) return error.InvalidDirectoryBlob;

    return .{
        .files = files,
        .directories = dirs,
    };
}

pub fn buildTree(allocator: Allocator, entries: []const TreeEntry) MerkleError!BuiltTree {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const s = scratch.allocator();

    const root = try s.create(BuilderDir);
    root.* = .{};

    for (entries) |entry| {
        try insertEntry(s, root, entry);
    }

    var blobs: std.ArrayList(SerializedBlob) = .empty;
    const root_digest = try finalizeDir(s, a, root, &blobs);

    return .{
        .arena = arena,
        .root_digest = root_digest,
        .blobs = try blobs.toOwnedSlice(a),
    };
}

pub fn buildAndStoreTree(
    io: Io,
    allocator: Allocator,
    cas: *LocalCas,
    entries: []const TreeEntry,
) !Digest {
    var tree = try buildTree(allocator, entries);
    defer tree.deinit();
    return try tree.storeInto(io, cas);
}

pub const WalkOptions = struct {
    exclude_git: bool = true,
};

pub fn hashDirectory(
    io: Io,
    allocator: Allocator,
    dir: Io.Dir,
    options: WalkOptions,
) !Digest {
    var walker = try dir.walk(allocator);
    defer walker.deinit();

    var entries: std.ArrayList(TreeEntry) = .empty;
    defer {
        for (entries.items) |e| allocator.free(e.path);
        entries.deinit(allocator);
    }

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;

        const norm = try normalizeRelPath(allocator, entry.path);
        if (options.exclude_git and isGitPath(norm)) {
            allocator.free(norm);
            continue;
        }
        errdefer allocator.free(norm);

        const st = try dir.statFile(io, entry.path, .{});
        const file_digest = try local_cas.hashFile(io, dir, entry.path);

        try entries.append(allocator, .{
            .path = norm,
            .digest = file_digest,
            .is_executable = isExecutablePermissions(st.permissions),
        });
    }

    var tree = try buildTree(allocator, entries.items);
    defer tree.deinit();
    return tree.root_digest;
}

pub fn ingestDirectory(
    io: Io,
    allocator: Allocator,
    cas: *LocalCas,
    dir: Io.Dir,
    options: WalkOptions,
) !Digest {
    var walker = try dir.walk(allocator);
    defer walker.deinit();

    var entries: std.ArrayList(TreeEntry) = .empty;
    defer {
        for (entries.items) |e| allocator.free(e.path);
        entries.deinit(allocator);
    }

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;

        const norm = try normalizeRelPath(allocator, entry.path);
        if (options.exclude_git and isGitPath(norm)) {
            allocator.free(norm);
            continue;
        }
        errdefer allocator.free(norm);

        const st = try dir.statFile(io, entry.path, .{});
        const file_digest = try cas.putFile(io, dir, entry.path);

        try entries.append(allocator, .{
            .path = norm,
            .digest = file_digest,
            .is_executable = isExecutablePermissions(st.permissions),
        });
    }

    return try buildAndStoreTree(io, allocator, cas, entries.items);
}

const BuilderDir = struct {
    files: std.StringHashMapUnmanaged(FileNode) = .empty,
    subdirs: std.StringHashMapUnmanaged(*BuilderDir) = .empty,
};

fn insertEntry(s: Allocator, root: *BuilderDir, entry: TreeEntry) MerkleError!void {
    if (entry.path.len == 0) return error.InvalidPath;
    if (entry.path[0] == '/' or entry.path[entry.path.len - 1] == '/') return error.InvalidPath;

    var cur = root;
    var it = std.mem.splitScalar(u8, entry.path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            return error.InvalidPath;
        }
        const is_last = it.peek() == null;
        if (is_last) {
            if (cur.subdirs.contains(seg)) return error.PathConflict;
            if (cur.files.contains(seg)) return error.DuplicatePath;
            try cur.files.put(s, seg, .{
                .name = seg,
                .digest = entry.digest,
                .is_executable = entry.is_executable,
            });
        } else {
            if (cur.files.contains(seg)) return error.PathConflict;
            const gop = try cur.subdirs.getOrPut(s, seg);
            if (!gop.found_existing) {
                const sub = try s.create(BuilderDir);
                sub.* = .{};
                gop.value_ptr.* = sub;
            }
            cur = gop.value_ptr.*;
        }
    }
}

fn finalizeDir(
    s: Allocator,
    out_alloc: Allocator,
    dir: *const BuilderDir,
    blobs: *std.ArrayList(SerializedBlob),
) MerkleError!Digest {
    var files: std.ArrayList(FileNode) = .empty;
    var fit = dir.files.valueIterator();
    while (fit.next()) |f| {
        try files.append(s, f.*);
    }
    std.mem.sort(FileNode, files.items, {}, struct {
        fn lessThan(_: void, a: FileNode, b: FileNode) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);

    var subdir_names: std.ArrayList([]const u8) = .empty;
    var dit = dir.subdirs.keyIterator();
    while (dit.next()) |k| {
        try subdir_names.append(s, k.*);
    }
    std.mem.sort([]const u8, subdir_names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    var dirs: std.ArrayList(DirectoryEntry) = .empty;
    for (subdir_names.items) |sub_name| {
        const sub_ptr = dir.subdirs.get(sub_name).?;
        const sub_digest = try finalizeDir(s, out_alloc, sub_ptr, blobs);
        try dirs.append(s, .{
            .name = sub_name,
            .digest = sub_digest,
        });
    }

    const bytes = try serializeDirectoryNode(out_alloc, .{
        .files = files.items,
        .directories = dirs.items,
    });
    const digest = Digest.fromBytes(bytes);
    try blobs.append(out_alloc, .{
        .digest = digest,
        .bytes = bytes,
    });
    return digest;
}

fn normalizeRelPath(allocator: Allocator, path: []const u8) Allocator.Error![]u8 {
    const out = try allocator.dupe(u8, path);
    if (Io.Dir.path.sep != '/') {
        std.mem.replaceScalar(u8, out, Io.Dir.path.sep, '/');
    }
    return out;
}

fn isGitPath(norm_path: []const u8) bool {
    return std.mem.eql(u8, norm_path, ".git") or
        std.mem.startsWith(u8, norm_path, ".git/");
}

fn isExecutablePermissions(perms: Io.File.Permissions) bool {
    return perms.toMode() & 0o111 != 0;
}

fn appendU32Le(list: *std.ArrayList(u8), allocator: Allocator, value: u32) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, value, .little);
    try list.appendSlice(allocator, &buf);
}

fn appendU64Le(list: *std.ArrayList(u8), allocator: Allocator, value: u64) Allocator.Error!void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, value, .little);
    try list.appendSlice(allocator, &buf);
}

fn readSlice(bytes: []const u8, pos: *usize, len: usize) MerkleError![]const u8 {
    if (bytes.len - pos.* < len) return error.InvalidDirectoryBlob;
    const s = bytes[pos.* .. pos.* + len];
    pos.* += len;
    return s;
}

fn readU32Le(bytes: []const u8, pos: *usize) MerkleError!u32 {
    const s = try readSlice(bytes, pos, 4);
    return std.mem.readInt(u32, s[0..4], .little);
}

fn readU64Le(bytes: []const u8, pos: *usize) MerkleError!u64 {
    const s = try readSlice(bytes, pos, 8);
    return std.mem.readInt(u64, s[0..8], .little);
}

test "Merkle root digest is identical regardless of input insertion order" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    const d_main = try cas.putBytes(io, "pub fn main() void {}");
    const d_util = try cas.putBytes(io, "pub const x = 42;");
    const d_readme = try cas.putBytes(io, "# Project");
    const d_nested = try cas.putBytes(io, "nested module");

    const order_a = [_]TreeEntry{
        .{ .path = "src/main.zig", .digest = d_main },
        .{ .path = "src/sub/deep.zig", .digest = d_nested },
        .{ .path = "README.md", .digest = d_readme },
        .{ .path = "src/util.zig", .digest = d_util },
    };

    const order_b = [_]TreeEntry{
        .{ .path = "src/util.zig", .digest = d_util },
        .{ .path = "README.md", .digest = d_readme },
        .{ .path = "src/main.zig", .digest = d_main },
        .{ .path = "src/sub/deep.zig", .digest = d_nested },
    };

    const order_c = [_]TreeEntry{
        .{ .path = "src/sub/deep.zig", .digest = d_nested },
        .{ .path = "src/main.zig", .digest = d_main },
        .{ .path = "src/util.zig", .digest = d_util },
        .{ .path = "README.md", .digest = d_readme },
    };

    const root_a = try buildAndStoreTree(io, gpa, &cas, &order_a);
    const root_b = try buildAndStoreTree(io, gpa, &cas, &order_b);
    const root_c = try buildAndStoreTree(io, gpa, &cas, &order_c);

    try std.testing.expect(root_a.eql(root_b));
    try std.testing.expect(root_b.eql(root_c));

    const root_bytes = try cas.getBytes(io, gpa, root_a);
    defer gpa.free(root_bytes);

    const root_node = try deserializeDirectoryNode(gpa, root_bytes);
    defer gpa.free(root_node.files);
    defer gpa.free(root_node.directories);

    try std.testing.expectEqual(@as(usize, 1), root_node.files.len);
    try std.testing.expectEqualStrings("README.md", root_node.files[0].name);
    try std.testing.expect(root_node.files[0].digest.eql(d_readme));

    try std.testing.expectEqual(@as(usize, 1), root_node.directories.len);
    try std.testing.expectEqualStrings("src", root_node.directories[0].name);

    const src_bytes = try cas.getBytes(io, gpa, root_node.directories[0].digest);
    defer gpa.free(src_bytes);

    const src_node = try deserializeDirectoryNode(gpa, src_bytes);
    defer gpa.free(src_node.files);
    defer gpa.free(src_node.directories);

    try std.testing.expectEqual(@as(usize, 2), src_node.files.len);
    try std.testing.expectEqualStrings("main.zig", src_node.files[0].name);
    try std.testing.expectEqualStrings("util.zig", src_node.files[1].name);
    try std.testing.expectEqual(@as(usize, 1), src_node.directories.len);
    try std.testing.expectEqualStrings("sub", src_node.directories[0].name);
}

test "Merkle tree rejects invalid, duplicate, and conflicting paths" {
    const gpa = std.testing.allocator;
    const d = Digest.fromBytes("x");

    try std.testing.expectError(
        error.DuplicatePath,
        buildTree(gpa, &.{
            .{ .path = "a/b.txt", .digest = d },
            .{ .path = "a/b.txt", .digest = d },
        }),
    );

    try std.testing.expectError(
        error.PathConflict,
        buildTree(gpa, &.{
            .{ .path = "a/b", .digest = d },
            .{ .path = "a/b/c.txt", .digest = d },
        }),
    );

    try std.testing.expectError(
        error.InvalidPath,
        buildTree(gpa, &.{
            .{ .path = "../escape.txt", .digest = d },
        }),
    );
}

test "hashDirectory and ingestDirectory exclude .git and produce matching digests" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    try tmp.dir.createDirPath(io, "tree/.git/objects");
    try tmp.dir.createDirPath(io, "tree/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/.git/objects/fake", .data = "ignored" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/src/lib.zig", .data = "pub const v = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/BUILD.kdl", .data = "zig_library \"lib\" {}\n" });

    var tree_dir = try tmp.dir.openDir(io, "tree", .{ .iterate = true });
    defer tree_dir.close(io);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);

    const hashed_only = try hashDirectory(io, gpa, tree_dir, .{ .exclude_git = true });
    try std.testing.expectEqual(@as(usize, 0), try cas.blobCount(io));

    const ingested = try ingestDirectory(io, gpa, &cas, tree_dir, .{ .exclude_git = true });
    try std.testing.expect(hashed_only.eql(ingested));
    try std.testing.expect(cas.contains(io, ingested));
    try std.testing.expectEqual(@as(usize, 4), try cas.blobCount(io));
}

test "deserializeDirectoryNode rejects entry counts the blob is too short to hold" {
    const gpa = std.testing.allocator;
    const counts = [_][2]u32{ .{ 0xffff_ffff, 0 }, .{ 0, 0xffff_ffff } };
    for (counts) |c| {
        var blob: std.ArrayList(u8) = .empty;
        defer blob.deinit(gpa);
        try blob.appendSlice(gpa, magic);
        try appendU32Le(&blob, gpa, c[0]);
        try appendU32Le(&blob, gpa, c[1]);
        try std.testing.expectError(error.InvalidDirectoryBlob, deserializeDirectoryNode(gpa, blob.items));
    }
}
