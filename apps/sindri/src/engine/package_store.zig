const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const local_cas = @import("../cas/local_cas.zig");
const digest_mod = @import("../cas/digest.zig");
const diagnostic = @import("diagnostic.zig");
const externals = @import("externals.zig");

const Diagnostic = diagnostic.Diagnostic;
const Digest = digest_mod.Digest;

pub const max_parallel_fetches = 16;
pub const fetch_attempts = 3;

pub const StoreSpec = struct {
    what: []const u8,
    name: []const u8,
    dest_rel: []const u8,
    marker: []const u8,
    read_only: bool = false,
};

pub fn install(
    io: Io,
    gpa: Allocator,
    ws_root: []const u8,
    store_root: []const u8,
    spec: StoreSpec,
    ctx: anytype,
    comptime fill: fn (@TypeOf(ctx), Io.Dir, Io.Dir) anyerror!void,
    diag: ?*Diagnostic,
) !void {
    var ws_dir = try Io.Dir.openDirAbsolute(io, ws_root, .{});
    defer ws_dir.close(io);
    var store_dir = try Io.Dir.openDirAbsolute(io, store_root, .{});
    defer store_dir.close(io);
    const marker_rel = try std.fmt.allocPrint(gpa, "{s}/" ++ externals.marker_name, .{spec.dest_rel});
    defer gpa.free(marker_rel);
    if (externals.installState(io, store_dir, marker_rel, spec.marker, spec.read_only) == .complete) return;

    const parent = Io.Dir.path.dirname(spec.dest_rel).?;
    try store_dir.createDirPath(io, parent);
    const install_lock = try externals.lockInstall(io, gpa, store_dir, spec.dest_rel);
    defer install_lock.close(io);
    switch (externals.installState(io, store_dir, marker_rel, spec.marker, spec.read_only)) {
        .complete => return,
        .unsealed => return externals.seal(io, store_dir, spec.dest_rel, marker_rel),
        .missing => {},
    }
    var tmp_name_buf: [64]u8 = undefined;
    const tmp_rel = try std.fmt.allocPrint(gpa, "{s}/.tmp-{s}", .{ parent, local_cas.LocalCas.nextTempName("store", &tmp_name_buf) });
    defer gpa.free(tmp_rel);
    externals.deleteTreeForce(io, store_dir, tmp_rel);
    try store_dir.createDirPath(io, tmp_rel);
    var keep_tmp = false;
    defer if (!keep_tmp) externals.deleteTreeForce(io, store_dir, tmp_rel);

    {
        var tmp_dir = try store_dir.openDir(io, tmp_rel, .{ .iterate = true });
        defer tmp_dir.close(io);
        try fill(ctx, ws_dir, tmp_dir);
        externals.finishTemp(io, tmp_dir, spec.marker, spec.read_only) catch |err| {
            diagnostic.report(diag, "{s} '{s}': failed to make the store read-only: {s}", .{ spec.what, spec.name, @errorName(err) });
            return err;
        };
    }

    externals.publish(io, store_dir, tmp_rel, spec.dest_rel, marker_rel, spec.read_only) catch |err| {
        diagnostic.report(diag, "{s} '{s}': failed to move the store into {s}: {s}", .{ spec.what, spec.name, spec.dest_rel, @errorName(err) });
        return err;
    };
    keep_tmp = true;
}

pub fn readLockfile(io: Io, gpa: Allocator, ws_dir: Io.Dir, what: []const u8, name: []const u8, rel: []const u8, expected_sha256: [32]u8, diag: ?*Diagnostic) ![]u8 {
    const bytes = ws_dir.readFileAlloc(io, rel, gpa, .limited(64 * 1024 * 1024)) catch |err| {
        diagnostic.report(diag, "{s} '{s}': cannot read {s}: {s}", .{ what, name, rel, @errorName(err) });
        return err;
    };
    errdefer gpa.free(bytes);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    if (!std.mem.eql(u8, &hash, &expected_sha256)) {
        diagnostic.report(diag, "{s} '{s}': {s} changed during the build; run it again", .{ what, name, rel });
        return error.LockfileChanged;
    }
    return bytes;
}

pub fn forEachParallel(comptime Job: type, jobs: []Job, ctx: anytype, comptime run: fn (@TypeOf(ctx), *Job) anyerror!void) !void {
    if (jobs.len == 0) return;
    const Shared = struct {
        jobs: []Job,
        ctx: @TypeOf(ctx),
        next: std.atomic.Value(usize) = .init(0),
        failed: std.atomic.Value(bool) = .init(false),

        fn worker(s: *@This()) void {
            while (!s.failed.load(.acquire)) {
                const i = s.next.fetchAdd(1, .monotonic);
                if (i >= s.jobs.len) return;
                run(s.ctx, &s.jobs[i]) catch |err| {
                    s.jobs[i].err = err;
                    s.failed.store(true, .release);
                };
            }
        }
    };
    var shared: Shared = .{ .jobs = jobs, .ctx = ctx };
    const n_threads = @min(max_parallel_fetches, jobs.len);
    var threads: [max_parallel_fetches]std.Thread = undefined;
    var spawned: usize = 0;
    while (spawned < n_threads) : (spawned += 1) {
        threads[spawned] = std.Thread.spawn(.{}, Shared.worker, .{&shared}) catch |err| {
            if (spawned == 0) return err;
            break;
        };
    }
    for (threads[0..spawned]) |t| t.join();
}

pub fn openVerified(io: Io, cas: *local_cas.LocalCas, d: Digest, comptime Hash: type, expected: [Hash.digest_length]u8) !?Io.File {
    const hex = d.toHex();
    const file = cas.blobs_dir.openFile(io, &hex, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    errdefer file.close(io);
    var h = Hash.init(.{});
    var chunk: [64 * 1024]u8 = undefined;
    var off: u64 = 0;
    while (true) {
        const n = try file.readPositional(io, &.{&chunk}, off);
        if (n == 0) break;
        h.update(chunk[0..n]);
        off += n;
    }
    if (!std.mem.eql(u8, &h.finalResult(), &expected)) {
        file.close(io);
        return null;
    }
    return file;
}

pub const TestRegistry = struct {
    server: Io.net.Server,
    io: Io,
    routes: []const Route,
    requests: usize,
    served: std.atomic.Value(usize) = .init(0),

    pub const Route = struct { path: []const u8, body: []const u8 };

    pub fn run(self: *TestRegistry) void {
        var n: usize = 0;
        while (n < self.requests) : (n += 1) {
            var stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);
            _ = self.served.fetchAdd(1, .monotonic);
            var recv_buf: [4096]u8 = undefined;
            var send_buf: [4096]u8 = undefined;
            var net_reader = stream.reader(self.io, &recv_buf);
            var net_writer = stream.writer(self.io, &send_buf);
            var http_server = std.http.Server.init(&net_reader.interface, &net_writer.interface);
            var req = http_server.receiveHead() catch return;
            const body: ?[]const u8 = for (self.routes) |r| {
                if (std.mem.eql(u8, r.path, req.head.target)) break r.body;
            } else null;
            if (body) |b|
                req.respond(b, .{ .keep_alive = false }) catch return
            else
                req.respond("", .{ .status = .not_found, .keep_alive = false }) catch return;
        }
    }
};

pub const TestWorkspace = struct {
    tmp: std.testing.TmpDir,
    root: [:0]const u8,
    cas: local_cas.LocalCas,
    store: Io.Dir,

    pub fn init(gpa: Allocator, lockfile_rel: []const u8, lockfile: []const u8) !TestWorkspace {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = lockfile_rel, .data = lockfile });
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(root);
        var cas = try local_cas.LocalCas.init(io, gpa, root);
        errdefer cas.deinit(io);
        return .{ .tmp = tmp, .root = root, .cas = cas, .store = try tmp.dir.openDir(io, ".sindri", .{}) };
    }

    pub fn deinit(self: *TestWorkspace, gpa: Allocator) void {
        self.store.close(std.testing.io);
        self.cas.deinit(std.testing.io);
        gpa.free(self.root);
        externals.deleteTreeForce(std.testing.io, self.tmp.dir, ".sindri");
        self.tmp.cleanup();
    }
};

test "install from several processes sharing a store fills the store once" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer externals.deleteTreeForce(io, tmp.dir, "toolchains");
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const Fill = struct {
        calls: std.atomic.Value(usize) = .init(0),
        fn run(f: *@This(), _: Io.Dir, dest: Io.Dir) !void {
            _ = f.calls.fetchAdd(1, .monotonic);
            for (0..32) |i| {
                var name: [16]u8 = undefined;
                try dest.writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&name, "f{d}", .{i}), .data = "x" });
            }
        }
    };
    var fill: Fill = .{};
    const spec: StoreSpec = .{ .what = "test", .name = "s", .dest_rel = "toolchains/s", .marker = "m", .read_only = true };
    const Worker = struct {
        root: []const u8,
        fill: *Fill,
        spec: StoreSpec,
        err: ?anyerror = null,
        fn run(w: *@This()) void {
            install(std.testing.io, std.testing.allocator, w.root, w.root, w.spec, w.fill, Fill.run, null) catch |e| {
                w.err = e;
            };
        }
    };
    const n = 6;
    var workers: [n]Worker = undefined;
    var threads: [n]std.Thread = undefined;
    for (&workers, &threads) |*w, *t| {
        w.* = .{ .root = root, .fill = &fill, .spec = spec };
        t.* = try std.Thread.spawn(.{}, Worker.run, .{w});
    }
    for (threads) |t| t.join();
    for (workers) |w| if (w.err) |e| return e;
    try std.testing.expectEqual(@as(usize, 1), fill.calls.load(.monotonic));

    var store = try tmp.dir.openDir(io, "toolchains/s", .{ .iterate = true });
    defer store.close(io);
    var count: usize = 0;
    var it = store.iterate();
    while (try it.next(io)) |_| count += 1;
    try std.testing.expectEqual(@as(usize, 33), count);
}

test "a lockless reader never finds a read-only store ready while it is writable" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer externals.deleteTreeForce(io, tmp.dir, "stores");
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const rounds = 200;
    const Fill = struct {
        fn run(_: void, _: Io.Dir, dest: Io.Dir) !void {
            try dest.writeFile(std.testing.io, .{ .sub_path = "f", .data = "x" });
        }
    };
    const Watcher = struct {
        dir: Io.Dir,
        round: std.atomic.Value(usize) = .init(0),
        done: std.atomic.Value(bool) = .init(false),
        ready_seen: usize = 0,
        writable_seen: bool = false,
        fn run(w: *@This()) void {
            const t_io = std.testing.io;
            var name: [32]u8 = undefined;
            var marker: [48]u8 = undefined;
            var file: [48]u8 = undefined;
            while (!w.done.load(.acquire)) {
                const i = w.round.load(.acquire);
                const rel = std.fmt.bufPrint(&name, "stores/s{d}", .{i}) catch unreachable;
                const marker_rel = std.fmt.bufPrint(&marker, "stores/s{d}/" ++ externals.marker_name, .{i}) catch unreachable;
                if (externals.installState(t_io, w.dir, marker_rel, "m", true) != .complete) continue;
                w.ready_seen += 1;
                const file_rel = std.fmt.bufPrint(&file, "stores/s{d}/f", .{i}) catch unreachable;
                for ([_][]const u8{ rel, file_rel }) |p| {
                    const st = w.dir.statFile(t_io, p, .{}) catch continue;
                    if (st.permissions.toMode() & 0o222 != 0) w.writable_seen = true;
                }
            }
        }
    };
    var watcher: Watcher = .{ .dir = tmp.dir };
    const thread = try std.Thread.spawn(.{}, Watcher.run, .{&watcher});
    for (0..rounds) |i| {
        var name: [32]u8 = undefined;
        const dest_rel = try std.fmt.bufPrint(&name, "stores/s{d}", .{i});
        watcher.round.store(i, .release);
        try install(io, gpa, root, root, .{ .what = "test", .name = "s", .dest_rel = dest_rel, .marker = "m", .read_only = true }, {}, Fill.run, null);
        const st = try tmp.dir.statFile(io, dest_rel, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0), st.permissions.toMode() & 0o222);
    }
    watcher.done.store(true, .release);
    thread.join();
    try std.testing.expect(watcher.ready_seen > 0);
    try std.testing.expect(!watcher.writable_seen);
}

test "a store moved into place but not yet made read-only is not ready, and the next install finishes it without refilling it" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    defer externals.deleteTreeForce(io, tmp.dir, "toolchains");
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    try tmp.dir.createDirPath(io, "toolchains/s");
    try tmp.dir.writeFile(io, .{ .sub_path = "toolchains/s/f", .data = "kept" });
    try tmp.dir.writeFile(io, .{ .sub_path = "toolchains/s/" ++ externals.marker_name, .data = "m" });
    const Fill = struct {
        fn run(_: void, _: Io.Dir, _: Io.Dir) !void {
            return error.Refilled;
        }
    };
    const marker_rel = "toolchains/s/" ++ externals.marker_name;
    try std.testing.expectEqual(externals.InstallState.unsealed, externals.installState(io, tmp.dir, marker_rel, "m", true));
    try install(io, gpa, root, root, .{ .what = "test", .name = "s", .dest_rel = "toolchains/s", .marker = "m", .read_only = true }, {}, Fill.run, null);
    const st = try tmp.dir.statFile(io, "toolchains/s", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0), st.permissions.toMode() & 0o222);
    const kept = try tmp.dir.readFileAlloc(io, "toolchains/s/f", gpa, .limited(16));
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("kept", kept);
    try std.testing.expectEqual(externals.InstallState.complete, externals.installState(io, tmp.dir, marker_rel, "m", true));
}
