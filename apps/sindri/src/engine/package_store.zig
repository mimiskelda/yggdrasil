const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const local_cas = @import("../cas/local_cas.zig");
const digest_mod = @import("../cas/digest.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");
const externals = @import("externals.zig");
const fetch_mod = @import("../cas/fetch.zig");
const plugin_store_protocol = @import("plugin_store_protocol.zig");

const Diagnostic = diagnostic.Diagnostic;
const Digest = digest_mod.Digest;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha512 = std.crypto.hash.sha2.Sha512;

pub const max_parallel_fetches = 16;
pub const fetch_attempts = fetch_mod.download_attempts;

pub const StoreSpec = struct {
    what: []const u8,
    name: []const u8,
    dest_rel: []const u8,
    marker: []const u8,
    read_only: bool = false,
    tree_read_only: ?*const bool = null,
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
    const Fill = struct {
        ctx: @TypeOf(ctx),
        ws_dir: Io.Dir,

        fn run(f: *const @This(), _: Io, tmp_dir: Io.Dir) anyerror!void {
            try fill(f.ctx, f.ws_dir, tmp_dir);
        }
    };
    const filler: Fill = .{ .ctx = ctx, .ws_dir = ws_dir };
    try externals.installDir(io, gpa, store_dir, .{
        .what = spec.what,
        .name = spec.name,
        .dest_rel = spec.dest_rel,
        .marker = spec.marker,
        .read_only = spec.read_only,
        .tree_read_only = spec.tree_read_only,
    }, "store", .{
        .read_only_failed = "{s} '{s}': failed to make the store read-only: {s}",
        .publish_failed = "{s} '{s}': failed to move the store into {s}: {s}",
    }, &filler, Fill.run, diag);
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

pub const Pin = plugin_store_protocol.Pin;

pub const pins_dir = "cache/pins";

pub fn openPinned(fetcher: *fetch_mod.Fetcher, url: []const u8, pin: Pin, step: *[]const u8, failure: *fetch_mod.Failure) !Io.File {
    return switch (pin) {
        .sha256 => |h| openCachedOrFetch(fetcher, url, h, step, failure),
        .sha512 => |h| openIndexedOrFetch(fetcher, url, "sha512", Sha512, h, step, failure),
    };
}

fn openCachedOrFetch(fetcher: *fetch_mod.Fetcher, url: []const u8, sha256: [32]u8, step: *[]const u8, failure: *fetch_mod.Failure) !Io.File {
    const io = fetcher.io;
    const cas = fetcher.cas;
    step.* = "fetch";
    if (cas.statHash(io, sha256)) |blob| {
        step.* = "verify";
        if (try openVerified(io, cas, blob, Sha256, sha256)) |file| return file;
        const hex = blob.toHex();
        cas.blobs_dir.deleteFile(io, &hex) catch {};
        step.* = "fetch";
    }
    return (try fetchPinnedRetrying(fetcher, url, Sha256, sha256, failure)).file;
}

pub fn pinIndexPath(comptime algorithm: []const u8, comptime Hash: type, hash: [Hash.digest_length]u8) [pins_dir.len + algorithm.len + 2 + 2 * Hash.digest_length]u8 {
    return (pins_dir ++ "/" ++ algorithm ++ "/").* ++ std.fmt.bytesToHex(hash, .lower);
}

fn openIndexedOrFetch(
    fetcher: *fetch_mod.Fetcher,
    url: []const u8,
    comptime algorithm: []const u8,
    comptime Hash: type,
    expected: [Hash.digest_length]u8,
    step: *[]const u8,
    failure: *fetch_mod.Failure,
) !Io.File {
    const io = fetcher.io;
    const dir = pins_dir ++ "/" ++ algorithm;
    var root = try Io.Dir.openDirAbsolute(io, fetcher.cas.store_path, .{});
    defer root.close(io);
    const rel_array = pinIndexPath(algorithm, Hash, expected);
    const rel: []const u8 = &rel_array;
    step.* = "fetch";
    var line_buf: [Digest.line_max_len]u8 = undefined;
    const cached: ?Digest = if (root.readFile(io, rel, &line_buf)) |line| Digest.parseLine(line) else |_| null;
    if (cached) |blob| {
        step.* = "verify";
        if (try openVerified(io, fetcher.cas, blob, Hash, expected)) |file| return file;
        step.* = "fetch";
    }
    root.deleteFile(io, rel) catch {};
    const pinned = try fetchPinnedRetrying(fetcher, url, Hash, expected, failure);
    errdefer pinned.file.close(io);
    try root.createDirPath(io, dir);
    try local_cas.LocalCas.writeFileAtomic(io, root, dir ++ "/.tmp", root, rel, pinned.digest.formatLine(&line_buf), .{});
    return pinned.file;
}

pub fn fetchPinnedRetrying(fetcher: *fetch_mod.Fetcher, url: []const u8, comptime Hash: type, expected: [Hash.digest_length]u8, failure: *fetch_mod.Failure) !fetch_mod.Fetcher.Pinned {
    return retrying(fetcher, failure, fetch_mod.Fetcher.fetchPinned, .{ fetcher, url, Hash, expected });
}

pub fn fetchOpenRetrying(fetcher: *fetch_mod.Fetcher, url: []const u8, max_bytes: u64, failure: *fetch_mod.Failure) !fetch_mod.Fetcher.Pinned {
    return retrying(fetcher, failure, fetch_mod.Fetcher.fetchOpen, .{ fetcher, url, max_bytes });
}

fn retrying(fetcher: *fetch_mod.Fetcher, failure: *fetch_mod.Failure, comptime fetch: anytype, args: anytype) !fetch_mod.Fetcher.Pinned {
    var attempt: usize = 1;
    while (true) : (attempt += 1) {
        if (@call(.auto, fetch, args)) |p| return p else |err| switch (err) {
            error.HashMismatch, error.OutOfMemory => return err,
            error.ResponseTooLarge, error.LinkLocalAddress, error.RedirectRefused => {
                failure.* = fetcher.last_failure;
                failure.attempts = attempt;
                return err;
            },
            else => {
                if (attempt == fetch_attempts or fetcher.last_failure.isClientError()) {
                    failure.* = fetcher.last_failure;
                    failure.attempts = attempt;
                    return err;
                }
                try fetcher.backoff(attempt);
            },
        }
    }
}

pub const checked_pins = "checked";
const checked_pin_domain = "sindri-checked-pin-v2\x00";

pub fn checkedPinKey(checked: []const u8, format_name: []const u8, url: []const u8) [32]u8 {
    var h = Sha256.init(.{});
    h.update(checked_pin_domain);
    for ([_][]const u8{ checked, format_name, url }) |part| {
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, part.len, .little);
        h.update(&len);
        h.update(part);
    }
    return h.finalResult();
}

pub fn checkedPinPath(key: [32]u8) [pins_dir.len + checked_pins.len + 2 + 64]u8 {
    return pinIndexPath(checked_pins, Sha256, key);
}

pub const Unverified = struct {
    file: Io.File,
    digest: Digest,
    indexed: bool,
};

pub fn openCheckedOrFetch(fetcher: *fetch_mod.Fetcher, url: []const u8, key: [32]u8, max_bytes: u64, step: *[]const u8, failure: *fetch_mod.Failure) !Unverified {
    const io = fetcher.io;
    var root = try Io.Dir.openDirAbsolute(io, fetcher.cas.store_path, .{});
    defer root.close(io);
    const rel_array = checkedPinPath(key);
    const rel: []const u8 = &rel_array;
    step.* = "fetch";
    var line_buf: [Digest.line_max_len]u8 = undefined;
    const cached: ?Digest = if (root.readFile(io, rel, &line_buf)) |line| Digest.parseLine(line) else |_| null;
    if (cached) |blob| {
        step.* = "verify";
        if (try openVerified(io, fetcher.cas, blob, Sha256, blob.hash)) |file| return .{ .file = file, .digest = blob, .indexed = true };
        step.* = "fetch";
    }
    root.deleteFile(io, rel) catch {};
    const got = try fetchOpenRetrying(fetcher, url, max_bytes, failure);
    return .{ .file = got.file, .digest = got.digest, .indexed = false };
}

pub fn indexCheckedPin(io: Io, store_path: []const u8, key: [32]u8, blob: Digest) !void {
    var root = try Io.Dir.openDirAbsolute(io, store_path, .{});
    defer root.close(io);
    const dir = pins_dir ++ "/" ++ checked_pins;
    const rel = checkedPinPath(key);
    var line_buf: [Digest.line_max_len]u8 = undefined;
    try root.createDirPath(io, dir);
    try local_cas.LocalCas.writeFileAtomic(io, root, dir ++ "/.tmp", root, &rel, blob.formatLine(&line_buf), .{});
}

pub fn dropCheckedPin(io: Io, store_path: []const u8, key: [32]u8) void {
    var root = Io.Dir.openDirAbsolute(io, store_path, .{}) catch return;
    defer root.close(io);
    const rel = checkedPinPath(key);
    root.deleteFile(io, &rel) catch {};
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

const FlakyServer = struct {
    server: Io.net.Server,
    io: Io,
    body: []const u8,
    failures: usize,
    requests: usize,
    failure_status: std.http.Status = .service_unavailable,
    max_download_bytes: u64 = (fetch_mod.Limits{}).max_download_bytes,
    served: usize = 0,

    fn run(self: *FlakyServer) void {
        while (self.served < self.requests) {
            var stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);
            self.served += 1;
            var recv_buf: [4096]u8 = undefined;
            var send_buf: [4096]u8 = undefined;
            var net_reader = stream.reader(self.io, &recv_buf);
            var net_writer = stream.writer(self.io, &send_buf);
            var http_server = std.http.Server.init(&net_reader.interface, &net_writer.interface);
            var req = http_server.receiveHead() catch return;
            if (self.served <= self.failures)
                req.respond("", .{ .status = self.failure_status, .keep_alive = false }) catch return
            else
                req.respond(self.body, .{ .keep_alive = false }) catch return;
        }
    }

    fn fetch(self: *FlakyServer, cas: *local_cas.LocalCas, expected: [32]u8, failure: *fetch_mod.Failure) !fetch_mod.Fetcher.Pinned {
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/blob", .{self.server.socket.address.getPort()});
        const t = try std.Thread.spawn(.{}, run, .{self});
        defer t.join();
        var fetcher = fetch_mod.Fetcher.init(std.testing.io, std.testing.allocator, cas);
        fetcher.retry_delay = .zero;
        fetcher.limits.max_download_bytes = self.max_download_bytes;
        return fetchPinnedRetrying(&fetcher, url, Sha256, expected, failure);
    }
};

fn flakyServer(body: []const u8, failures: usize, requests: usize) !FlakyServer {
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    return .{ .server = try addr.listen(std.testing.io, .{ .reuse_address = true }), .io = std.testing.io, .body = body, .failures = failures, .requests = requests };
}

test "fetchPinnedRetrying retries failed downloads up to fetch_attempts and records the last failure" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ws = try TestWorkspace.init(gpa, "lock", "");
    defer ws.deinit(gpa);
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("payload", &sum, .{});

    var flaky = try flakyServer("payload", fetch_attempts - 1, fetch_attempts);
    defer flaky.server.deinit(io);
    var failure: fetch_mod.Failure = .{};
    const pinned = try flaky.fetch(&ws.cas, sum, &failure);
    defer pinned.file.close(io);
    try std.testing.expectEqual(@as(usize, fetch_attempts), flaky.served);
    try std.testing.expectEqual(@as(usize, 0), failure.attempts);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("payload", buf[0..try pinned.file.readPositional(io, &.{&buf}, 0)]);

    var down = try flakyServer("payload", fetch_attempts, fetch_attempts);
    defer down.server.deinit(io);
    if (down.fetch(&ws.cas, sum, &failure)) |p| {
        p.file.close(io);
        return error.TestUnexpectedResult;
    } else |_| {}
    try std.testing.expectEqual(@as(usize, fetch_attempts), down.served);
    try std.testing.expectEqual(@as(usize, fetch_attempts), failure.attempts);
}

test "fetchPinnedRetrying does not retry a download that does not match its pin" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ws = try TestWorkspace.init(gpa, "lock", "");
    defer ws.deinit(gpa);
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("payload", &sum, .{});

    var tampered = try flakyServer("tampered", 0, 1);
    defer tampered.server.deinit(io);
    var failure: fetch_mod.Failure = .{};
    try std.testing.expectError(error.HashMismatch, tampered.fetch(&ws.cas, sum, &failure));
    try std.testing.expectEqual(@as(usize, 1), tampered.served);
    try std.testing.expectEqual(@as(usize, 0), try ws.cas.blobCount(io));
}

test "fetchPinnedRetrying does not retry a download over its byte limit and records the limit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ws = try TestWorkspace.init(gpa, "lock", "");
    defer ws.deinit(gpa);
    var sum: [32]u8 = undefined;
    Sha256.hash("payload", &sum, .{});

    var big = try flakyServer("payload", 0, 1);
    big.max_download_bytes = 6;
    defer big.server.deinit(io);
    var failure: fetch_mod.Failure = .{};
    try std.testing.expectError(error.ResponseTooLarge, big.fetch(&ws.cas, sum, &failure));
    try std.testing.expectEqual(@as(usize, 1), big.served);
    try std.testing.expectEqual(@as(usize, 0), try ws.cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try ws.cas.tmpCount(io));
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(" (the response passed its 6-byte limit; 1 attempt)", try std.fmt.bufPrint(&buf, "{f}", .{failure}));
}

test "fetchPinnedRetrying does not retry an HTTP 4xx response and records its status" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ws = try TestWorkspace.init(gpa, "lock", "");
    defer ws.deinit(gpa);
    var sum: [32]u8 = undefined;
    Sha256.hash("payload", &sum, .{});

    var gone = try flakyServer("payload", 1, 1);
    gone.failure_status = .not_found;
    defer gone.server.deinit(io);
    var failure: fetch_mod.Failure = .{};
    try std.testing.expectError(error.HttpFailed, gone.fetch(&ws.cas, sum, &failure));
    try std.testing.expectEqual(@as(usize, 1), gone.served);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(" (HTTP 404; 1 attempt)", try std.fmt.bufPrint(&buf, "{f}", .{failure}));
}

test "fetchPinnedRetrying waits longer before each retry" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ws = try TestWorkspace.init(gpa, "lock", "");
    defer ws.deinit(gpa);
    var sum: [32]u8 = undefined;
    Sha256.hash("payload", &sum, .{});

    var flaky = try flakyServer("payload", fetch_attempts - 1, fetch_attempts);
    defer flaky.server.deinit(io);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/blob", .{flaky.server.socket.address.getPort()});
    const t = try std.Thread.spawn(.{}, FlakyServer.run, .{&flaky});
    var fetcher = fetch_mod.Fetcher.init(io, gpa, &ws.cas);
    fetcher.retry_delay = .fromMilliseconds(20);
    var failure: fetch_mod.Failure = .{};
    const started = Io.Timestamp.now(io, .awake).nanoseconds;
    const pinned = fetchPinnedRetrying(&fetcher, url, Sha256, sum, &failure);
    t.join();
    const p = try pinned;
    p.file.close(io);
    const waited_ms = @divTrunc(Io.Timestamp.now(io, .awake).nanoseconds - started, std.time.ns_per_ms);
    try std.testing.expect(waited_ms >= 20 + 40);
}
