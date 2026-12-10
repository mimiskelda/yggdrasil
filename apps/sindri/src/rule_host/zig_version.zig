const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const source_cache = @import("../cas/source_cache.zig");
const local_cas = @import("../cas/local_cas.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");

const StatKey = source_cache.StatKey;
const Diagnostic = diagnostic.Diagnostic;

const header = "sindri-zig-version v1\n";
const file_prefix = "zig-version-";

pub const zig_not_found_message = "zig not found; install the mise-pinned zig or set SINDRI_ZIG";

pub fn queryZigVersion(io: Io, allocator: Allocator, zig_bin: []const u8, diag: ?*Diagnostic) ![]u8 {
    const res = std.process.run(allocator, io, .{
        .argv = &.{ zig_bin, "version" },
    }) catch |err| switch (err) {
        error.FileNotFound => {
            diagnostic.report(diag, "{s} (tried `{s}`)", .{ zig_not_found_message, zig_bin });
            return error.ZigNotFound;
        },
        else => return err,
    };
    defer allocator.free(res.stderr);
    errdefer allocator.free(res.stdout);
    if (!res.term.success()) {
        diagnostic.report(diag, "`{s} version` failed: {s}", .{ zig_bin, std.mem.trim(u8, res.stderr, " \t\r\n") });
        return error.ZigCompileFailed;
    }
    return res.stdout;
}

pub const Entry = struct {
    stat: StatKey,
    recorded_ns: i96,
    version: []const u8,
};

pub fn encode(a: Allocator, entry: Entry) Allocator.Error![]u8 {
    return std.fmt.allocPrint(a, header ++ "{d} {d} {d} {d} {d} {d}\n{s}", .{
        entry.stat.size,
        entry.stat.mtime_ns,
        entry.stat.ctime_ns,
        entry.stat.inode,
        entry.recorded_ns,
        entry.version.len,
        entry.version,
    });
}

pub fn decode(bytes: []const u8) ?Entry {
    if (!std.mem.startsWith(u8, bytes, header)) return null;
    const rest = bytes[header.len..];
    const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse return null;
    var fields = std.mem.splitScalar(u8, rest[0..nl], ' ');
    const size = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null;
    const mtime = std.fmt.parseInt(i96, fields.next() orelse return null, 10) catch return null;
    const ctime = std.fmt.parseInt(i96, fields.next() orelse return null, 10) catch return null;
    const inode = std.fmt.parseInt(Io.File.INode, fields.next() orelse return null, 10) catch return null;
    const recorded = std.fmt.parseInt(i96, fields.next() orelse return null, 10) catch return null;
    const len = std.fmt.parseInt(usize, fields.next() orelse return null, 10) catch return null;
    if (fields.next() != null) return null;
    const version = rest[nl + 1 ..];
    if (version.len != len) return null;
    return .{
        .stat = .{ .size = size, .mtime_ns = mtime, .ctime_ns = ctime, .inode = inode },
        .recorded_ns = recorded,
        .version = version,
    };
}

pub fn usable(entry: Entry, current: StatKey, now_ns: i96) bool {
    return entry.stat.eql(current) and entry.recorded_ns <= now_ns and
        source_cache.isTrustworthy(entry.stat, entry.recorded_ns);
}

pub fn isNativeZig(real_path: []const u8, head: []const u8) bool {
    const base = Io.Dir.path.basename(real_path);
    if (!std.mem.eql(u8, base, "zig") and !std.mem.eql(u8, base, "zig.exe")) return false;
    return !std.mem.startsWith(u8, head, "#!");
}

pub fn cacheFileName(real_path: []const u8) [file_prefix.len + 64]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(real_path, &digest, .{});
    return (file_prefix ++ "").* ++ std.fmt.bytesToHex(digest, .lower);
}

pub fn searchPath(io: Io, a: Allocator, name: []const u8, path_env: ?[]const u8) Allocator.Error!?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return name;
    var dirs = std.mem.splitScalar(u8, path_env orelse return null, ':');
    while (dirs.next()) |dir| {
        const candidate = try Io.Dir.path.join(a, &.{ if (dir.len == 0) "." else dir, name });
        const st = Io.Dir.cwd().statFile(io, candidate, .{}) catch continue;
        if (st.kind != .file) continue;
        if (st.permissions.toMode() & 0o111 == 0) continue;
        return candidate;
    }
    return null;
}

const Binary = struct {
    real_path: []const u8,
    stat: StatKey,
};

fn identify(io: Io, a: Allocator, found: []const u8) Allocator.Error!?Binary {
    const real_path = Io.Dir.cwd().realPathFileAlloc(io, found, a) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const file = Io.Dir.cwd().openFile(io, real_path, .{}) catch return null;
    defer file.close(io);
    const st = file.stat(io) catch return null;
    var head: [2]u8 = undefined;
    const n = file.readPositionalAll(io, &head, 0) catch return null;
    if (!isNativeZig(real_path, head[0..n])) return null;
    return .{ .real_path = real_path, .stat = .fromStat(st) };
}

pub fn get(io: Io, gpa: Allocator, cache_dir: Io.Dir, zig_bin: []const u8, path_env: ?[]const u8, diag: ?*Diagnostic) ![]u8 {
    return getAt(io, gpa, cache_dir, zig_bin, path_env, diag, Io.Timestamp.now(io, .real).nanoseconds);
}

fn getAt(io: Io, gpa: Allocator, cache_dir: Io.Dir, zig_bin: []const u8, path_env: ?[]const u8, diag: ?*Diagnostic, now_ns: i96) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const found = try searchPath(io, a, zig_bin, path_env) orelse
        return queryZigVersion(io, gpa, zig_bin, diag);
    const binary = try identify(io, a, found) orelse
        return queryZigVersion(io, gpa, found, diag);
    const name = cacheFileName(binary.real_path);
    if (cache_dir.readFileAlloc(io, &name, a, .limited(4096))) |bytes| {
        if (decode(bytes)) |entry| if (usable(entry, binary.stat, now_ns)) return gpa.dupe(u8, entry.version);
    } else |_| {}
    const version = try queryZigVersion(io, gpa, found, diag);
    errdefer gpa.free(version);
    if (source_cache.isTrustworthy(binary.stat, now_ns)) store(io, a, cache_dir, &name, .{ .stat = binary.stat, .recorded_ns = now_ns, .version = version }) catch {};
    return version;
}

fn store(io: Io, a: Allocator, cache_dir: Io.Dir, name: []const u8, entry: Entry) !void {
    const bytes = try encode(a, entry);
    var buf: [64]u8 = undefined;
    const tmp = local_cas.LocalCas.nextTempName("zig-version", &buf);
    try cache_dir.writeFile(io, .{ .sub_path = tmp, .data = bytes });
    Io.Dir.rename(cache_dir, tmp, cache_dir, name, io) catch |err| {
        cache_dir.deleteFile(io, tmp) catch {};
        return err;
    };
}

const testing = std.testing;

test "an entry survives encoding, and a truncated or foreign file is no entry" {
    const entry: Entry = .{
        .stat = .{ .size = 170_000_000, .mtime_ns = 1_700_000_000_000_000_000, .ctime_ns = 1_700_000_000_500_000_000, .inode = 4242 },
        .recorded_ns = 1_800_000_000_000_000_000,
        .version = "0.17.1\n",
    };
    const bytes = try encode(testing.allocator, entry);
    defer testing.allocator.free(bytes);
    const back = decode(bytes).?;
    try testing.expect(back.stat.eql(entry.stat));
    try testing.expectEqual(entry.recorded_ns, back.recorded_ns);
    try testing.expectEqualStrings(entry.version, back.version);
    try testing.expectEqual(@as(?Entry, null), decode(bytes[0 .. bytes.len - 1]));
    try testing.expectEqual(@as(?Entry, null), decode("0.17.1\n"));
}

test "an entry is usable only for the same stat, recorded after the binary settled and not in the future" {
    const s: i96 = std.time.ns_per_s;
    const st: StatKey = .{ .size = 10, .mtime_ns = 100 * s, .ctime_ns = 100 * s, .inode = 1 };
    const entry: Entry = .{ .stat = st, .recorded_ns = 200 * s, .version = "0.17.1" };
    try testing.expect(usable(entry, st, 300 * s));
    var replaced = st;
    replaced.mtime_ns += 1;
    try testing.expect(!usable(entry, replaced, 300 * s));
    var other_inode = st;
    other_inode.inode = 2;
    try testing.expect(!usable(entry, other_inode, 300 * s));
    try testing.expect(!usable(entry, st, 150 * s));
    const racy: Entry = .{ .stat = st, .recorded_ns = 101 * s, .version = "0.17.1" };
    try testing.expect(!usable(racy, st, 300 * s));
}

test "only a native binary whose real name is zig is cached, not a shim script or a version manager" {
    try testing.expect(isNativeZig("/opt/zig/0.17.1/zig", "\x7fE"));
    try testing.expect(!isNativeZig("/home/jdoe/.asdf/shims/zig", "#!"));
    try testing.expect(!isNativeZig("/usr/local/bin/mise", "\xcf\xfa"));
}

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    cache: Io.Dir,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(testing.io, "bin");
        try tmp.dir.createDirPath(testing.io, "cache");
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(root);
        const cache = try tmp.dir.openDir(testing.io, "cache", .{ .iterate = true });
        return .{ .tmp = tmp, .root = root, .cache = cache };
    }

    fn deinit(self: *Fixture) void {
        self.cache.close(testing.io);
        testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn writeZig(self: *Fixture, name: []const u8, script: []const u8) !void {
        const path = try std.fmt.allocPrint(testing.allocator, "bin/{s}", .{name});
        defer testing.allocator.free(path);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = script, .flags = .{ .permissions = .executable_file } });
    }

    fn binDir(self: *Fixture) ![]u8 {
        return Io.Dir.path.join(testing.allocator, &.{ self.root, "bin" });
    }

    fn entries(self: *Fixture) !usize {
        var n: usize = 0;
        var it = self.cache.iterate();
        while (try it.next(testing.io)) |_| n += 1;
        return n;
    }
};

test "searchPath finds the first executable on PATH and leaves a path with a slash alone" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try fx.writeZig("zig", "#!/bin/sh\n");
    try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = "zig", .data = "not executable" });
    const bin = try fx.binDir();
    defer testing.allocator.free(bin);
    const path_env = try std.fmt.allocPrint(testing.allocator, "{s}:/nonexistent:{s}", .{ fx.root, bin });
    defer testing.allocator.free(path_env);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const found = (try searchPath(testing.io, arena.allocator(), "zig", path_env)).?;
    try testing.expect(std.mem.startsWith(u8, found, bin));
    try testing.expectEqualStrings("/opt/zig", (try searchPath(testing.io, arena.allocator(), "/opt/zig", null)).?);
    try testing.expectEqual(@as(?[]const u8, null), try searchPath(testing.io, arena.allocator(), "zig", null));
}

test "get asks a script zig every time and caches nothing for it" {
    var fx = try Fixture.init();
    defer fx.deinit();
    try fx.writeZig("zig", "#!/bin/sh\necho 1.0\n");
    const bin = try fx.binDir();
    defer testing.allocator.free(bin);
    const v = try getAt(testing.io, testing.allocator, fx.cache, "zig", bin, null, Io.Timestamp.now(testing.io, .real).nanoseconds + 3600 * std.time.ns_per_s);
    defer testing.allocator.free(v);
    try testing.expectEqualStrings("1.0\n", v);
    try testing.expectEqual(@as(usize, 0), try fx.entries());
}

test "get serves a settled native zig's version from the cache, and asks again for a fresh or changed binary" {
    var fx = try Fixture.init();
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const process_path = if (std.c.getenv("PATH")) |p| std.mem.span(p) else return error.SkipZigTest;
    const real_zig = try searchPath(testing.io, arena.allocator(), "zig", process_path) orelse return error.SkipZigTest;
    const real = try Io.Dir.cwd().realPathFileAlloc(testing.io, real_zig, arena.allocator());
    const binary = try identify(testing.io, arena.allocator(), real) orelse return error.SkipZigTest;
    const bin = try fx.binDir();
    defer testing.allocator.free(bin);
    const link = try Io.Dir.path.join(arena.allocator(), &.{ bin, "zig" });
    try Io.Dir.cwd().symLink(testing.io, real, link, .{});
    const s: i96 = std.time.ns_per_s;
    const settled_at = @max(binary.stat.mtime_ns, binary.stat.ctime_ns) + 10 * s;

    const fresh = try getAt(testing.io, testing.allocator, fx.cache, "zig", bin, null, settled_at - 9 * s);
    defer testing.allocator.free(fresh);
    try testing.expect(fresh.len > 0);
    try testing.expectEqual(@as(usize, 0), try fx.entries());

    const asked = try getAt(testing.io, testing.allocator, fx.cache, "zig", bin, null, settled_at);
    defer testing.allocator.free(asked);
    try testing.expectEqualStrings(fresh, asked);
    try testing.expectEqual(@as(usize, 1), try fx.entries());

    const seeded = try encode(arena.allocator(), .{ .stat = binary.stat, .recorded_ns = settled_at, .version = "cached\n" });
    try fx.cache.writeFile(testing.io, .{ .sub_path = &cacheFileName(binary.real_path), .data = seeded });
    const hit = try getAt(testing.io, testing.allocator, fx.cache, link, null, null, settled_at + s);
    defer testing.allocator.free(hit);
    try testing.expectEqualStrings("cached\n", hit);

    var other = binary.stat;
    other.inode +%= 1;
    const stale = try encode(arena.allocator(), .{ .stat = other, .recorded_ns = settled_at, .version = "cached\n" });
    try fx.cache.writeFile(testing.io, .{ .sub_path = &cacheFileName(binary.real_path), .data = stale });
    const changed = try getAt(testing.io, testing.allocator, fx.cache, "zig", bin, null, settled_at + s);
    defer testing.allocator.free(changed);
    try testing.expectEqualStrings(fresh, changed);
}
