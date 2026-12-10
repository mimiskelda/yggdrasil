const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const digest_mod = @import("digest.zig");
const local_cas = @import("local_cas.zig");
const le_codec = @import("le_codec.zig");

pub const Digest = digest_mod.Digest;
pub const ActionDigest = Digest;
pub const LocalCas = local_cas.LocalCas;

pub const ActionCacheError = error{
    CorruptActionResult,
} || Allocator.Error;

pub const OutputFile = struct {
    path: []const u8,
    digest: Digest,
    is_executable: bool = false,
};

pub fn outputsMatch(outputs: []const []const u8, files: []const OutputFile) bool {
    if (outputs.len != files.len) return false;
    for (outputs) |o| {
        var count: usize = 0;
        for (files) |f| {
            if (std.mem.eql(u8, f.path, o)) count += 1;
        }
        if (count != 1) return false;
    }
    for (files) |f| {
        for (outputs) |o| {
            if (std.mem.eql(u8, f.path, o)) break;
        } else return false;
    }
    return true;
}

pub const ActionResult = struct {
    arena: std.heap.ArenaAllocator,
    output_files: []const OutputFile,
    exit_code: i32,
    stdout_digest: Digest,
    stderr_digest: Digest,

    pub fn deinit(self: *ActionResult) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn create(
        allocator: Allocator,
        output_files: []const OutputFile,
        exit_code: i32,
        stdout_digest: Digest,
        stderr_digest: Digest,
    ) Allocator.Error!ActionResult {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();

        const files = try a.alloc(OutputFile, output_files.len);
        for (output_files, 0..) |f, i| {
            files[i] = .{
                .path = try a.dupe(u8, f.path),
                .digest = f.digest,
                .is_executable = f.is_executable,
            };
        }
        std.mem.sort(OutputFile, files, {}, struct {
            fn lessThan(_: void, lhs: OutputFile, rhs: OutputFile) bool {
                return std.mem.order(u8, lhs.path, rhs.path) == .lt;
            }
        }.lessThan);

        return .{
            .arena = arena,
            .output_files = files,
            .exit_code = exit_code,
            .stdout_digest = stdout_digest,
            .stderr_digest = stderr_digest,
        };
    }
};

const result_magic = "SACR\x01";

pub fn serializeActionResult(allocator: Allocator, result: *const ActionResult) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, result_magic);
    try le_codec.appendInt(i32, &out, allocator, result.exit_code);
    try le_codec.appendDigest(&out, allocator, result.stdout_digest);
    try le_codec.appendDigest(&out, allocator, result.stderr_digest);

    try le_codec.appendInt(u32, &out, allocator, @intCast(result.output_files.len));
    for (result.output_files) |f| {
        try le_codec.appendInt(u32, &out, allocator, @intCast(f.path.len));
        try out.appendSlice(allocator, f.path);
        try le_codec.appendDigest(&out, allocator, f.digest);
        try out.append(allocator, if (f.is_executable) 1 else 0);
    }

    return out.toOwnedSlice(allocator);
}

const min_output_file_len = 4 + 32 + 8 + 1;

pub fn deserializeActionResult(allocator: Allocator, bytes: []const u8) ActionCacheError!ActionResult {
    return decodeActionResult(allocator, bytes) catch |err| switch (err) {
        error.Truncated => error.CorruptActionResult,
        else => |e| e,
    };
}

fn decodeActionResult(allocator: Allocator, bytes: []const u8) (ActionCacheError || le_codec.Error)!ActionResult {
    if (bytes.len < result_magic.len or !std.mem.eql(u8, bytes[0..result_magic.len], result_magic)) {
        return error.CorruptActionResult;
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var r: le_codec.Reader = .{ .bytes = bytes, .pos = result_magic.len };
    const exit_code = try r.int(i32);
    const stdout_digest = try r.digest();
    const stderr_digest = try r.digest();

    const file_count = try r.int(u32);
    if (file_count > r.remaining() / min_output_file_len) return error.CorruptActionResult;
    const files = try a.alloc(OutputFile, file_count);
    for (files) |*f| {
        const path_raw = try r.slice(try r.int(u32));
        const digest = try r.digest();
        const exec_byte = (try r.slice(1))[0];
        if (exec_byte > 1) return error.CorruptActionResult;
        f.* = .{
            .path = try a.dupe(u8, path_raw),
            .digest = digest,
            .is_executable = exec_byte == 1,
        };
    }

    if (r.pos != bytes.len) return error.CorruptActionResult;

    return .{
        .arena = arena,
        .output_files = files,
        .exit_code = exit_code,
        .stdout_digest = stdout_digest,
        .stderr_digest = stderr_digest,
    };
}

pub const ActionCache = struct {
    allocator: Allocator,
    ac_dir: Io.Dir,
    tmp_dir: Io.Dir,

    pub fn init(io: Io, allocator: Allocator, monorepo_root: []const u8) !ActionCache {
        const store = try Io.Dir.path.join(allocator, &.{ monorepo_root, ".sindri" });
        defer allocator.free(store);
        return open(io, allocator, store);
    }

    pub fn open(io: Io, allocator: Allocator, store_path: []const u8) !ActionCache {
        try Io.Dir.cwd().createDirPath(io, store_path);
        var store_dir = try Io.Dir.openDirAbsolute(io, store_path, .{});
        defer store_dir.close(io);

        try store_dir.createDirPath(io, "cas/ac");
        try store_dir.createDirPath(io, "cas/tmp");

        var ac_dir = try store_dir.openDir(io, "cas/ac", .{ .iterate = true });
        errdefer ac_dir.close(io);

        const tmp_dir = try store_dir.openDir(io, "cas/tmp", .{ .iterate = true });

        return .{
            .allocator = allocator,
            .ac_dir = ac_dir,
            .tmp_dir = tmp_dir,
        };
    }

    pub fn deinit(self: *ActionCache, io: Io) void {
        self.ac_dir.close(io);
        self.tmp_dir.close(io);
        self.* = undefined;
    }

    pub fn get(
        self: *const ActionCache,
        io: Io,
        allocator: Allocator,
        cas: *const LocalCas,
        action_digest: ActionDigest,
    ) !?ActionResult {
        const hex = action_digest.toHex();
        const bytes = self.ac_dir.readFileAlloc(io, &hex, allocator, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer allocator.free(bytes);

        var result = deserializeActionResult(allocator, bytes) catch return null;
        errdefer result.deinit();

        if (!cas.contains(io, result.stdout_digest) or !cas.contains(io, result.stderr_digest)) {
            result.deinit();
            return null;
        }
        for (result.output_files) |f| {
            if (!cas.contains(io, f.digest)) {
                result.deinit();
                return null;
            }
        }
        return result;
    }

    pub fn put(
        self: *ActionCache,
        io: Io,
        action_digest: ActionDigest,
        result: *const ActionResult,
    ) !void {
        const bytes = try serializeActionResult(self.allocator, result);
        defer self.allocator.free(bytes);

        const hex = action_digest.toHex();
        try LocalCas.writeFileAtomic(io, self.tmp_dir, "ac", self.ac_dir, &hex, bytes, .{});
    }
};

test "ActionCache put/get round-trips and validates CAS blob presence" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var cas = try LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try ActionCache.init(io, gpa, root);
    defer ac.deinit(io);

    const out_d = try cas.putBytes(io, "built artifact");
    const stdout_d = try cas.putBytes(io, "ok\n");
    const stderr_d = try cas.putBytes(io, "");

    var result = try ActionResult.create(
        gpa,
        &.{.{ .path = "pkg/out.bin", .digest = out_d, .is_executable = true }},
        0,
        stdout_d,
        stderr_d,
    );
    defer result.deinit();

    const key = Digest.fromBytes("action");

    try std.testing.expect((try ac.get(io, gpa, &cas, key)) == null);

    try ac.put(io, key, &result);
    var loaded = (try ac.get(io, gpa, &cas, key)).?;
    defer loaded.deinit();

    try std.testing.expectEqual(@as(i32, 0), loaded.exit_code);
    try std.testing.expect(loaded.stdout_digest.eql(stdout_d));
    try std.testing.expect(loaded.stderr_digest.eql(stderr_d));
    try std.testing.expectEqual(@as(usize, 1), loaded.output_files.len);
    try std.testing.expectEqualStrings("pkg/out.bin", loaded.output_files[0].path);
    try std.testing.expect(loaded.output_files[0].digest.eql(out_d));
    try std.testing.expect(loaded.output_files[0].is_executable);

    const out_hex = out_d.toHex();
    try cas.blobs_dir.deleteFile(io, &out_hex);
    try std.testing.expect((try ac.get(io, gpa, &cas, key)) == null);
}

test "deserializeActionResult rejects a file count the payload is too short to hold" {
    var bytes: [result_magic.len + 4 + 2 * (32 + 8) + 4]u8 = @splat(0);
    @memcpy(bytes[0..result_magic.len], result_magic);
    @memset(bytes[bytes.len - 4 ..], 0xff);
    try std.testing.expectError(error.CorruptActionResult, deserializeActionResult(std.testing.allocator, &bytes));
}

test "outputsMatch requires each declared output exactly once" {
    const d = Digest.fromBytes("x");
    const files = [_]OutputFile{ .{ .path = "b", .digest = d }, .{ .path = "a", .digest = d } };
    try std.testing.expect(outputsMatch(&.{ "a", "b" }, &files));
    try std.testing.expect(!outputsMatch(&.{"a"}, &files));
    try std.testing.expect(!outputsMatch(&.{ "a", "c" }, &files));
    const dup = [_]OutputFile{ .{ .path = "a", .digest = d }, .{ .path = "a", .digest = d } };
    try std.testing.expect(!outputsMatch(&.{ "a", "b" }, &dup));
    const undeclared = [_]OutputFile{ .{ .path = "a", .digest = d }, .{ .path = "undeclared", .digest = d } };
    try std.testing.expect(!outputsMatch(&.{ "a", "a" }, &undeclared));
}
