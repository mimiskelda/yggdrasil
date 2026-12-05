const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const digest_mod = @import("digest.zig");
const local_cas = @import("local_cas.zig");
const ir = @import("../engine/ir.zig");

pub const Digest = digest_mod.Digest;
pub const ActionDigest = Digest;
pub const LocalCas = local_cas.LocalCas;
pub const Action = ir.Action;

pub const ActionCacheError = error{
    CorruptActionResult,
} || Allocator.Error;

pub const OutputFile = struct {
    path: []const u8,
    digest: Digest,
    is_executable: bool = false,
};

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

    pub fn clone(self: *const ActionResult, allocator: Allocator) Allocator.Error!ActionResult {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();

        const files = try a.alloc(OutputFile, self.output_files.len);
        for (self.output_files, 0..) |f, i| {
            files[i] = .{
                .path = try a.dupe(u8, f.path),
                .digest = f.digest,
                .is_executable = f.is_executable,
            };
        }
        return .{
            .arena = arena,
            .output_files = files,
            .exit_code = self.exit_code,
            .stdout_digest = self.stdout_digest,
            .stderr_digest = self.stderr_digest,
        };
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

const action_digest_domain = "sindri-action-v1\x00";
const result_magic = "SACR\x01";

pub fn computeActionDigest(
    allocator: Allocator,
    action: Action,
    input_root_digest: Digest,
) Allocator.Error!ActionDigest {
    return computeActionDigestWithToolchains(allocator, action, input_root_digest, &.{});
}

pub fn computeActionDigestWithToolchains(
    allocator: Allocator,
    action: Action,
    input_root_digest: Digest,
    toolchain_digests: []const [32]u8,
) Allocator.Error!ActionDigest {
    std.debug.assert(toolchain_digests.len == action.toolchains.len);
    const sorted_env = try allocator.dupe(ir.EnvVar, action.env);
    defer allocator.free(sorted_env);
    std.mem.sort(ir.EnvVar, sorted_env, {}, struct {
        fn lt(_: void, a: ir.EnvVar, b: ir.EnvVar) bool {
            return std.mem.order(u8, a.key, b.key) == .lt;
        }
    }.lt);

    const sorted_outputs = try allocator.dupe([]const u8, action.outputs);
    defer allocator.free(sorted_outputs);
    std.mem.sort([]const u8, sorted_outputs, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    const sorted_props = try allocator.dupe(ir.Property, action.platform_properties);
    defer allocator.free(sorted_props);
    std.mem.sort(ir.Property, sorted_props, {}, struct {
        fn lt(_: void, a: ir.Property, b: ir.Property) bool {
            return std.mem.order(u8, a.key, b.key) == .lt;
        }
    }.lt);

    var hasher = Sha256.init(.{});
    var total_bytes: u64 = 0;

    hashUpdate(&hasher, &total_bytes, action_digest_domain);

    hashUpdateU32(&hasher, &total_bytes, @intCast(action.argv.len));
    for (action.argv) |arg| {
        hashUpdateBytes(&hasher, &total_bytes, arg);
    }

    hashUpdateU32(&hasher, &total_bytes, @intCast(sorted_env.len));
    for (sorted_env) |e| {
        hashUpdateBytes(&hasher, &total_bytes, e.key);
        hashUpdateBytes(&hasher, &total_bytes, e.value);
    }

    hashUpdate(&hasher, &total_bytes, &input_root_digest.hash);
    hashUpdateU64(&hasher, &total_bytes, input_root_digest.size_bytes);

    hashUpdateU32(&hasher, &total_bytes, @intCast(sorted_outputs.len));
    for (sorted_outputs) |out_path| {
        hashUpdateBytes(&hasher, &total_bytes, out_path);
    }

    hashUpdateU32(&hasher, &total_bytes, @intCast(sorted_props.len));
    for (sorted_props) |p| {
        hashUpdateBytes(&hasher, &total_bytes, p.key);
        hashUpdateBytes(&hasher, &total_bytes, p.value);
    }

    if (action.toolchains.len > 0) {
        hashUpdate(&hasher, &total_bytes, "toolchains\x00");
        hashUpdateU32(&hasher, &total_bytes, @intCast(action.toolchains.len));
        for (action.toolchains, toolchain_digests) |name, d| {
            hashUpdateBytes(&hasher, &total_bytes, name);
            hashUpdate(&hasher, &total_bytes, &d);
        }
    }

    var hash: [32]u8 = undefined;
    hasher.final(&hash);
    return .{
        .hash = hash,
        .size_bytes = total_bytes,
    };
}

fn hashUpdate(hasher: *Sha256, total: *u64, bytes: []const u8) void {
    hasher.update(bytes);
    total.* += bytes.len;
}

fn hashUpdateU32(hasher: *Sha256, total: *u64, v: u32) void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, v, .little);
    hashUpdate(hasher, total, &buf);
}

fn hashUpdateU64(hasher: *Sha256, total: *u64, v: u64) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, v, .little);
    hashUpdate(hasher, total, &buf);
}

fn hashUpdateBytes(hasher: *Sha256, total: *u64, bytes: []const u8) void {
    hashUpdateU32(hasher, total, @intCast(bytes.len));
    hashUpdate(hasher, total, bytes);
}

pub fn serializeActionResult(allocator: Allocator, result: *const ActionResult) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, result_magic);
    try appendI32Le(&out, allocator, result.exit_code);
    try out.appendSlice(allocator, &result.stdout_digest.hash);
    try appendU64Le(&out, allocator, result.stdout_digest.size_bytes);
    try out.appendSlice(allocator, &result.stderr_digest.hash);
    try appendU64Le(&out, allocator, result.stderr_digest.size_bytes);

    try appendU32Le(&out, allocator, @intCast(result.output_files.len));
    for (result.output_files) |f| {
        try appendU32Le(&out, allocator, @intCast(f.path.len));
        try out.appendSlice(allocator, f.path);
        try out.appendSlice(allocator, &f.digest.hash);
        try appendU64Le(&out, allocator, f.digest.size_bytes);
        try out.append(allocator, if (f.is_executable) 1 else 0);
    }

    return out.toOwnedSlice(allocator);
}

const min_output_file_len = 4 + 32 + 8 + 1;

pub fn deserializeActionResult(allocator: Allocator, bytes: []const u8) ActionCacheError!ActionResult {
    if (bytes.len < result_magic.len or !std.mem.eql(u8, bytes[0..result_magic.len], result_magic)) {
        return error.CorruptActionResult;
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var pos: usize = result_magic.len;
    const exit_code = try readI32Le(bytes, &pos);
    const stdout_digest = try readDigest(bytes, &pos);
    const stderr_digest = try readDigest(bytes, &pos);

    const file_count = try readU32Le(bytes, &pos);
    if (file_count > (bytes.len - pos) / min_output_file_len) return error.CorruptActionResult;
    const files = try a.alloc(OutputFile, file_count);
    for (files) |*f| {
        const path_len = try readU32Le(bytes, &pos);
        const path_raw = try readSlice(bytes, &pos, path_len);
        const digest = try readDigest(bytes, &pos);
        const exec_byte = (try readSlice(bytes, &pos, 1))[0];
        if (exec_byte > 1) return error.CorruptActionResult;
        f.* = .{
            .path = try a.dupe(u8, path_raw),
            .digest = digest,
            .is_executable = exec_byte == 1,
        };
    }

    if (pos != bytes.len) return error.CorruptActionResult;

    return .{
        .arena = arena,
        .output_files = files,
        .exit_code = exit_code,
        .stdout_digest = stdout_digest,
        .stderr_digest = stderr_digest,
    };
}

fn appendU32Le(list: *std.ArrayList(u8), allocator: Allocator, v: u32) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, v, .little);
    try list.appendSlice(allocator, &buf);
}

fn appendI32Le(list: *std.ArrayList(u8), allocator: Allocator, v: i32) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(i32, &buf, v, .little);
    try list.appendSlice(allocator, &buf);
}

fn appendU64Le(list: *std.ArrayList(u8), allocator: Allocator, v: u64) Allocator.Error!void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, v, .little);
    try list.appendSlice(allocator, &buf);
}

fn readSlice(bytes: []const u8, pos: *usize, len: usize) ActionCacheError![]const u8 {
    if (len > bytes.len - pos.*) return error.CorruptActionResult;
    const s = bytes[pos.* .. pos.* + len];
    pos.* += len;
    return s;
}

fn readU32Le(bytes: []const u8, pos: *usize) ActionCacheError!u32 {
    const s = try readSlice(bytes, pos, 4);
    return std.mem.readInt(u32, s[0..4], .little);
}

fn readI32Le(bytes: []const u8, pos: *usize) ActionCacheError!i32 {
    const s = try readSlice(bytes, pos, 4);
    return std.mem.readInt(i32, s[0..4], .little);
}

fn readU64Le(bytes: []const u8, pos: *usize) ActionCacheError!u64 {
    const s = try readSlice(bytes, pos, 8);
    return std.mem.readInt(u64, s[0..8], .little);
}

fn readDigest(bytes: []const u8, pos: *usize) ActionCacheError!Digest {
    const hash_slice = try readSlice(bytes, pos, 32);
    var hash: [32]u8 = undefined;
    @memcpy(&hash, hash_slice);
    const size_bytes = try readU64Le(bytes, pos);
    return .{ .hash = hash, .size_bytes = size_bytes };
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

        var tmp_name_buf: [64]u8 = undefined;
        const tmp_name = LocalCas.nextTempName("ac", &tmp_name_buf);

        var file = try self.tmp_dir.createFile(io, tmp_name, .{ .truncate = true });
        var cleanup_tmp = true;
        errdefer if (cleanup_tmp) self.tmp_dir.deleteFile(io, tmp_name) catch {};

        {
            defer file.close(io);
            var write_buf: [4096]u8 = undefined;
            var writer = file.writer(io, &write_buf);
            try writer.interface.writeAll(bytes);
            try writer.interface.flush();
        }

        const hex = action_digest.toHex();
        try Io.Dir.rename(self.tmp_dir, tmp_name, self.ac_dir, &hex, io);
        cleanup_tmp = false;
    }
};

test "computeActionDigestWithToolchains keys on toolchain names, digests and order" {
    const gpa = std.testing.allocator;
    const root = Digest.fromBytes("tree");
    const plain: Action = .{ .argv = &.{"bun"}, .env = &.{}, .input_depset = 0, .outputs = &.{"o"}, .platform_properties = &.{} };
    var with = plain;
    with.toolchains = &.{ "bun", "zig" };
    var swapped = plain;
    swapped.toolchains = &.{ "zig", "bun" };
    const bun_a: [32]u8 = @splat(1);
    const bun_b: [32]u8 = @splat(2);
    const zig: [32]u8 = @splat(3);

    const base = try computeActionDigest(gpa, plain, root);
    try std.testing.expect(base.eql(try computeActionDigestWithToolchains(gpa, plain, root, &.{})));
    const k1 = try computeActionDigestWithToolchains(gpa, with, root, &.{ bun_a, zig });
    try std.testing.expect(!k1.eql(base));
    try std.testing.expect(k1.eql(try computeActionDigestWithToolchains(gpa, with, root, &.{ bun_a, zig })));
    try std.testing.expect(!k1.eql(try computeActionDigestWithToolchains(gpa, with, root, &.{ bun_b, zig })));
    try std.testing.expect(!k1.eql(try computeActionDigestWithToolchains(gpa, swapped, root, &.{ zig, bun_a })));
}

test "the execution constraint is not part of the action key" {
    const gpa = std.testing.allocator;
    const root = Digest.fromBytes("tree");
    const anywhere: Action = .{ .argv = &.{"zig"}, .env = &.{}, .input_depset = 0, .outputs = &.{"o"}, .platform_properties = &.{}, .toolchains = &.{"zig"} };
    var native = anywhere;
    native.exec = .target;
    const tc: [32]u8 = @splat(7);
    try std.testing.expect((try computeActionDigestWithToolchains(gpa, anywhere, root, &.{tc})).eql(
        try computeActionDigestWithToolchains(gpa, native, root, &.{tc}),
    ));
}

test "computeActionDigest is deterministic and sensitive to all fields" {
    const gpa = std.testing.allocator;
    const root_a = Digest.fromBytes("tree-a");
    const root_b = Digest.fromBytes("tree-b");

    const base: Action = .{
        .argv = &.{ "/bin/sh", "-c", "cat a > out" },
        .env = &.{
            .{ .key = "Z", .value = "1" },
            .{ .key = "A", .value = "2" },
        },
        .input_depset = 0,
        .outputs = &.{ "b.out", "a.out" },
        .platform_properties = &.{
            .{ .key = "os", .value = "linux" },
            .{ .key = "arch", .value = "x86_64" },
        },
    };
    const reordered: Action = .{
        .argv = &.{ "/bin/sh", "-c", "cat a > out" },
        .env = &.{
            .{ .key = "A", .value = "2" },
            .{ .key = "Z", .value = "1" },
        },
        .input_depset = 99,
        .outputs = &.{ "a.out", "b.out" },
        .platform_properties = &.{
            .{ .key = "arch", .value = "x86_64" },
            .{ .key = "os", .value = "linux" },
        },
    };

    const d1 = try computeActionDigest(gpa, base, root_a);
    const d2 = try computeActionDigest(gpa, reordered, root_a);
    try std.testing.expect(d1.eql(d2));

    const d_diff_input = try computeActionDigest(gpa, base, root_b);
    try std.testing.expect(!d1.eql(d_diff_input));

    var diff_argv = base;
    diff_argv.argv = &.{ "/bin/sh", "-c", "cat b > out" };
    try std.testing.expect(!d1.eql(try computeActionDigest(gpa, diff_argv, root_a)));

    var diff_env = base;
    diff_env.env = &.{
        .{ .key = "A", .value = "3" },
        .{ .key = "Z", .value = "1" },
    };
    try std.testing.expect(!d1.eql(try computeActionDigest(gpa, diff_env, root_a)));

    var diff_prop = base;
    diff_prop.platform_properties = &.{
        .{ .key = "os", .value = "macos" },
        .{ .key = "arch", .value = "x86_64" },
    };
    try std.testing.expect(!d1.eql(try computeActionDigest(gpa, diff_prop, root_a)));
}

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

    const action: Action = .{
        .argv = &.{"/bin/true"},
        .env = &.{},
        .input_depset = 0,
        .outputs = &.{"pkg/out.bin"},
        .platform_properties = &.{},
    };
    const key = try computeActionDigest(gpa, action, Digest.fromBytes("empty-tree"));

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
