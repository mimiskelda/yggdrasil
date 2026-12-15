const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Error = error{ GitNotFound, GitFailed } || Allocator.Error;

pub const BlobReader = struct {
    io: Io,
    cwd: []const u8,
    rev: []const u8,
    child: ?std.process.Child = null,
    stdout: Io.File.Reader = undefined,
    buffer: [64 * 1024]u8 = undefined,
    broken: bool = false,
    spawned: usize = 0,

    pub fn init(io: Io, cwd: []const u8, rev: []const u8) BlobReader {
        return .{ .io = io, .cwd = cwd, .rev = rev };
    }

    pub fn deinit(self: *BlobReader) void {
        const child = if (self.child) |*c| c else return;
        if (child.stdin) |f| {
            f.close(self.io);
            child.stdin = null;
        }
        _ = child.wait(self.io) catch child.kill(self.io);
        self.child = null;
    }

    pub fn read(self: *BlobReader, a: Allocator, path: []const u8) Error!?[]const u8 {
        if (!batchSafe(path)) return self.readOne(a, path);
        const child = try self.process();
        const request = try std.fmt.allocPrint(a, "{s}:./{s}\n", .{ self.rev, path });
        child.stdin.?.writeStreamingAll(self.io, request) catch return self.fail();
        const r = &self.stdout.interface;
        const line = r.takeDelimiterInclusive('\n') catch return self.fail();
        const header = line[0 .. line.len - 1];
        if (std.mem.startsWith(u8, header, request[0 .. request.len - 1])) return null;
        const object = parseHeader(header) orelse return self.fail();
        if (!std.mem.eql(u8, object.kind, "blob")) {
            r.discardAll(object.size + 1) catch return self.fail();
            return null;
        }
        const bytes = r.readAllocAll(a, object.size) catch |err| {
            self.reset();
            return if (err == error.OutOfMemory) error.OutOfMemory else error.GitFailed;
        };
        const end = r.takeByte() catch return self.fail();
        if (end != '\n') return self.fail();
        return bytes;
    }

    fn process(self: *BlobReader) Error!*std.process.Child {
        if (self.broken or !batchSafe(self.rev)) return error.GitFailed;
        if (self.child) |*c| return c;
        self.child = std.process.spawn(self.io, .{
            .argv = &.{ "git", "-C", self.cwd, "cat-file", "--batch" },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch |err| switch (err) {
            error.FileNotFound => return error.GitNotFound,
            else => return error.GitFailed,
        };
        self.spawned += 1;
        self.stdout = self.child.?.stdout.?.readerStreaming(self.io, &self.buffer);
        return &self.child.?;
    }

    fn fail(self: *BlobReader) error{GitFailed} {
        self.reset();
        return error.GitFailed;
    }

    fn reset(self: *BlobReader) void {
        self.broken = true;
        if (self.child) |*c| c.kill(self.io);
        self.child = null;
    }

    fn readOne(self: *BlobReader, a: Allocator, path: []const u8) Error!?[]const u8 {
        const spec = try std.fmt.allocPrint(a, "{s}:./{s}", .{ self.rev, path });
        const res = std.process.run(a, self.io, .{ .argv = &.{ "git", "-C", self.cwd, "cat-file", "blob", spec } }) catch |err| switch (err) {
            error.FileNotFound => return error.GitNotFound,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.GitFailed,
        };
        self.spawned += 1;
        if (!res.term.success()) return null;
        return res.stdout;
    }
};

fn batchSafe(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "\r\n") == null;
}

const Header = struct { kind: []const u8, size: usize };

fn parseHeader(header: []const u8) ?Header {
    var it = std.mem.splitScalar(u8, header, ' ');
    const oid = it.next() orelse return null;
    const kind = it.next() orelse return null;
    const size = it.next() orelse return null;
    if (it.next() != null or oid.len == 0) return null;
    for (oid) |c| if (!std.ascii.isHex(c)) return null;
    return .{ .kind = kind, .size = std.fmt.parseInt(usize, size, 10) catch return null };
}

const testing = std.testing;

const Repo = struct {
    tmp: testing.TmpDir,
    root: []const u8,
    head: []const u8,

    fn deinit(self: *Repo) void {
        self.tmp.cleanup();
    }
};

fn gitOut(a: Allocator, cwd: []const u8, argv: []const []const u8) ![]const u8 {
    const res = try std.process.run(a, testing.io, .{ .argv = argv, .cwd = .{ .path = cwd } });
    if (!res.term.success()) return error.GitFailed;
    return res.stdout;
}

fn commitRepo(a: Allocator, files: []const [2][]const u8) !Repo {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    errdefer tmp.cleanup();
    for (files) |f| {
        if (Io.Dir.path.dirname(f[0])) |d| try tmp.dir.createDirPath(io, d);
        try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    _ = gitOut(a, root, &.{ "git", "init", "-q", "-b", "main" }) catch return error.SkipZigTest;
    _ = try gitOut(a, root, &.{ "git", "add", "-A" });
    _ = try gitOut(a, root, &.{ "git", "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-qm", "init" });
    const head = std.mem.trim(u8, try gitOut(a, root, &.{ "git", "rev-parse", "HEAD" }), " \r\n");
    return .{ .tmp = tmp, .root = root, .head = head };
}

test "reads present, missing and non-blob paths at a revision through one cat-file process, relative to the directory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var repo = try commitRepo(a, &.{
        .{ "pkg/a b.txt", "spaced\n" },
        .{ "pkg/odd'$\"*?[x]\\name", "odd" },
        .{ "pkg/dir/inner", "inner" },
        .{ "pkg/empty", "" },
        .{ "top", "top" },
    });
    defer repo.deinit();
    const pkg = try Io.Dir.path.join(a, &.{ repo.root, "pkg" });

    var reader = BlobReader.init(testing.io, pkg, repo.head);
    defer reader.deinit();
    try testing.expectEqualStrings("spaced\n", (try reader.read(a, "a b.txt")).?);
    try testing.expectEqual(null, try reader.read(a, "nope"));
    try testing.expectEqualStrings("odd", (try reader.read(a, "odd'$\"*?[x]\\name")).?);
    try testing.expectEqual(null, try reader.read(a, "dir"));
    try testing.expectEqualStrings("inner", (try reader.read(a, "dir/inner")).?);
    try testing.expectEqual(null, try reader.read(a, "top"));
    try testing.expectEqualStrings("", (try reader.read(a, "empty")).?);
    try testing.expectEqual(null, try reader.read(a, "a b.txt missing"));
    try testing.expectEqual(@as(usize, 1), reader.spawned);
}

test "reads a blob larger than the pipe and reader buffers, and many paths whose requests exceed a pipe buffer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, 3 * 1024 * 1024 + 17);
    for (big, 0..) |*b, i| b.* = @intCast(i % 251);
    const n = 600;
    var files: std.ArrayList([2][]const u8) = .empty;
    try files.append(a, .{ "big.bin", big });
    const long = try a.alloc(u8, 120);
    @memset(long, 'd');
    for (0..n) |i| {
        try files.append(a, .{ try std.fmt.allocPrint(a, "{s}/file {d}.txt", .{ long, i }), try std.fmt.allocPrint(a, "{d}", .{i}) });
    }
    var repo = try commitRepo(a, files.items);
    defer repo.deinit();

    var reader = BlobReader.init(testing.io, repo.root, repo.head);
    defer reader.deinit();
    try testing.expectEqualSlices(u8, big, (try reader.read(a, "big.bin")).?);
    var request_bytes: usize = 0;
    for (0..n) |i| {
        const path = try std.fmt.allocPrint(a, "{s}/file {d}.txt", .{ long, i });
        request_bytes += repo.head.len + path.len + 4;
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{d}", .{i}), (try reader.read(a, path)).?);
        try testing.expectEqual(null, try reader.read(a, try std.fmt.allocPrint(a, "{s}.gone", .{path})));
    }
    try testing.expectEqualSlices(u8, big, (try reader.read(a, "big.bin")).?);
    try testing.expect(request_bytes > 64 * 1024);
    try testing.expectEqual(@as(usize, 1), reader.spawned);
}

test "a path with a newline or carriage return cannot inject a request: it is read on its own" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var repo = try commitRepo(a, &.{
        .{ "secret", "secret" },
        .{ "x", "x" },
        .{ "line\nbreak", "newline" },
        .{ "cr\r", "carriage" },
    });
    defer repo.deinit();

    var reader = BlobReader.init(testing.io, repo.root, repo.head);
    defer reader.deinit();
    const injected = try std.fmt.allocPrint(a, "x\n{s}:./secret", .{repo.head});
    try testing.expectEqual(null, try reader.read(a, injected));
    try testing.expectEqualStrings("newline", (try reader.read(a, "line\nbreak")).?);
    try testing.expectEqualStrings("carriage", (try reader.read(a, "cr\r")).?);
    try testing.expectEqualStrings("x", (try reader.read(a, "x")).?);
    try testing.expectEqualStrings("secret", (try reader.read(a, "secret")).?);
    try testing.expectEqual(@as(usize, 4), reader.spawned);
}

test "an unknown revision reads every path as missing; a reader that never reads starts no process" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var repo = try commitRepo(a, &.{.{ "x", "x" }});
    defer repo.deinit();

    var unused = BlobReader.init(testing.io, repo.root, repo.head);
    unused.deinit();
    try testing.expectEqual(@as(usize, 0), unused.spawned);

    var reader = BlobReader.init(testing.io, repo.root, "0000000000000000000000000000000000000000");
    defer reader.deinit();
    try testing.expectEqual(null, try reader.read(a, "x"));
    try testing.expectEqual(null, try reader.read(a, "y"));
}
