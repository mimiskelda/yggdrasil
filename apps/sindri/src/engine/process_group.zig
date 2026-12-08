const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const posix = std.posix;
const Stream = @import("captured_stream.zig").Stream;

pub const Stdio = union(enum) {
    capture,
    inherit,
    tee: Tee,
};

pub const Tee = struct {
    stdout: Io.File,
    stderr: Io.File,
    log: Io.File,
};

pub const Options = struct {
    argv: []const []const u8,
    cwd: []const u8,
    environ_map: *const std.process.Environ.Map,
    stdio: Stdio = .capture,
    timeout_s: ?u64 = null,
    grace_s: u64 = 10,
    inherit_fd: ?posix.fd_t = null,
};

pub const Result = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,
    timed_out: bool,

    pub fn deinit(self: *Result, gpa: Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
        self.* = undefined;
    }
};

const supported = builtin.os.tag != .windows and builtin.os.tag != .wasi;

pub const Spool = struct {
    dir: Io.Dir,
    memory_limit: usize = default_memory_limit,
};

pub const default_memory_limit = 64 * 1024;

pub const CapturedResult = struct {
    term: std.process.Child.Term,
    stdout: Stream,
    stderr: Stream,
    timed_out: bool,

    pub fn deinit(self: *CapturedResult, io: Io, gpa: Allocator) void {
        self.stdout.deinit(io, gpa);
        self.stderr.deinit(io, gpa);
        self.* = undefined;
    }
};

pub fn run(io: Io, gpa: Allocator, opts: Options) !Result {
    var res = try runCaptured(io, gpa, opts, null);
    return .{ .term = res.term, .stdout = @constCast(res.stdout.take().bytes), .stderr = @constCast(res.stderr.take().bytes), .timed_out = res.timed_out };
}

pub fn runCaptured(io: Io, gpa: Allocator, opts: Options, spool: ?Spool) !CapturedResult {
    const own_group = supported and opts.timeout_s != null and
        !(opts.stdio != .capture and (Io.File.stdin().isTty(io) catch false));
    const capture = opts.stdio == .capture;
    const tee: ?Tee = if (opts.stdio == .tee) opts.stdio.tee else null;

    var merged: ?[2]posix.fd_t = null;
    if (tee) |t| if (sameFile(io, t.stdout, t.stderr)) {
        merged = Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch |err| {
            if (opts.inherit_fd) |fd| closeFd(fd);
            return err;
        };
    };
    defer if (merged) |fds| closeFd(fds[0]);
    const merged_write: std.process.SpawnOptions.StdIo = if (merged) |fds| .{ .file = .{ .handle = fds[1], .flags = .{ .nonblocking = false } } } else .pipe;
    const out_stdio: std.process.SpawnOptions.StdIo = if (capture) .pipe else if (tee != null) merged_write else .inherit;

    const inherit_buf: [1]Io.File = .{.{ .handle = opts.inherit_fd orelse -1, .flags = .{ .nonblocking = true } }};
    const inherit: []const Io.File = if (opts.inherit_fd != null) &inherit_buf else &.{};
    var child = std.process.spawn(io, .{
        .argv = opts.argv,
        .cwd = .{ .path = opts.cwd },
        .environ_map = opts.environ_map,
        .stdin = if (capture) .ignore else .inherit,
        .stdout = out_stdio,
        .stderr = out_stdio,
        .pgid = if (own_group) 0 else null,
        .inherit_files = inherit,
    }) catch |err| {
        if (opts.inherit_fd) |fd| closeFd(fd);
        if (merged) |fds| closeFd(fds[1]);
        return err;
    };
    if (opts.inherit_fd) |fd| closeFd(fd);
    if (merged) |fds| closeFd(fds[1]);
    const pid = child.id.?;
    var slot: ?usize = if (own_group) register(pid) else null;
    var reaped = false;
    defer if (!reaped) {
        if (own_group) signal(pid, true, .KILL);
        if (slot) |s| unregister(s);
        child.kill(io);
    };

    var timed_out: std.atomic.Value(bool) = .init(false);
    var watchdog: ?Io.Future(void) = null;
    if (supported) if (opts.timeout_s) |secs| {
        watchdog = try io.concurrent(watch, .{ io, pid, own_group, secs, opts.grace_s, &timed_out });
    };
    defer if (watchdog) |*w| w.cancel(io);

    var stdout: Stream = .empty;
    var stderr: Stream = .empty;
    errdefer {
        stdout.deinit(io, gpa);
        stderr.deinit(io, gpa);
    }
    if (capture) {
        var sinks: [2]Sink = .{ .init(io, gpa, spool), .init(io, gpa, spool) };
        defer for (&sinks) |*s| s.deinit();
        try drain(io, &.{ child.stdout.?, child.stderr.? }, &sinks);
        stdout = try sinks[0].finish();
        stderr = try sinks[1].finish();
    } else if (tee) |t| {
        var log: TeeLog = .{ .file = t.log };
        if (merged) |fds| {
            var sinks: [1]TeeSink = .{.{ .io = io, .out = t.stdout, .log = &log }};
            try drain(io, &.{.{ .handle = fds[0], .flags = .{ .nonblocking = false } }}, &sinks);
        } else {
            var sinks: [2]TeeSink = .{
                .{ .io = io, .out = t.stdout, .log = &log },
                .{ .io = io, .out = t.stderr, .log = &log },
            };
            try drain(io, &.{ child.stdout.?, child.stderr.? }, &sinks);
        }
    }

    if (watchdog) |*w| {
        try waitExited(io, pid);
        w.cancel(io);
        watchdog = null;
    }
    if (own_group and timed_out.load(.acquire)) signal(pid, true, .KILL);
    if (slot) |s| unregister(s);
    slot = null;
    const term = try child.wait(io);
    reaped = true;
    return .{ .term = term, .stdout = stdout, .stderr = stderr, .timed_out = timed_out.load(.acquire) };
}

fn sameFile(io: Io, a: Io.File, b: Io.File) bool {
    if (a.handle == b.handle) return true;
    const sa = a.stat(io) catch return false;
    const sb = b.stat(io) catch return false;
    return sa.inode == sb.inode and sa.kind == sb.kind and sa.ctime.nanoseconds == sb.ctime.nanoseconds;
}

const TeeLog = struct {
    file: Io.File,
    written: u64 = 0,
    ok: bool = true,
};

const TeeSink = struct {
    io: Io,
    out: Io.File,
    log: *TeeLog,
    buf: [16 * 1024]u8 = undefined,
    out_ok: bool = true,

    fn free(s: *TeeSink) ![]u8 {
        return &s.buf;
    }

    fn commit(s: *TeeSink, n: usize) !void {
        const chunk = s.buf[0..n];
        if (s.out_ok) s.out.writeStreamingAll(s.io, chunk) catch {
            s.out_ok = false;
        };
        if (!s.log.ok) return;
        s.log.file.writePositionalAll(s.io, chunk, s.log.written) catch {
            s.log.ok = false;
            return;
        };
        s.log.written += n;
    }
};

fn waitExited(io: Io, pid: posix.pid_t) !void {
    if (!supported) return;
    var info: std.c.siginfo_t = undefined;
    while (true) {
        const rc = waitid(P_PID, pid, &info, W_EXITED | W_NOWAIT);
        switch (std.c.errno(rc)) {
            .SUCCESS => return,
            .INTR => try io.checkCancel(),
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

const P_PID = 1;
const W_EXITED = 4;
const W_NOWAIT = if (builtin.os.tag.isDarwin()) 0x20 else 0x01000000;
extern "c" fn waitid(idtype: c_int, id: posix.pid_t, infop: *std.c.siginfo_t, options: c_int) c_int;

fn drain(io: Io, files: []const Io.File, sinks: anytype) !void {
    std.debug.assert(files.len == sinks.len and files.len <= 2);
    var storage: [2]Io.Operation.Storage = undefined;
    var vecs: [2][1][]u8 = undefined;
    var batch: Io.Batch = .init(storage[0..files.len]);
    defer batch.cancel(io);
    for (files, sinks, 0..) |f, *s, i| {
        vecs[i][0] = try s.free();
        batch.addAt(@intCast(i), .{ .file_read_streaming = .{ .file = f, .data = &vecs[i] } });
    }
    var open = files.len;
    while (open > 0) {
        try batch.awaitConcurrent(io, .none);
        while (batch.next()) |op| {
            const i = op.index;
            const n = op.result.file_read_streaming catch |err| switch (err) {
                error.EndOfStream => {
                    open -= 1;
                    continue;
                },
                else => |e| return e,
            };
            try sinks[i].commit(n);
            vecs[i][0] = try sinks[i].free();
            batch.addAt(i, .{ .file_read_streaming = .{ .file = files[i], .data = &vecs[i] } });
        }
    }
}

const Sink = struct {
    gpa: Allocator,
    io: Io,
    spool: ?Spool,
    buf: std.ArrayList(u8) = .empty,
    file: ?Io.File = null,
    hasher: std.crypto.hash.sha2.Sha256 = .init(.{}),
    written: u64 = 0,

    const min_read = 4096;

    fn init(io: Io, gpa: Allocator, spool: ?Spool) Sink {
        return .{ .gpa = gpa, .io = io, .spool = spool };
    }

    fn deinit(s: *Sink) void {
        s.buf.deinit(s.gpa);
        if (s.file) |f| f.close(s.io);
        s.* = undefined;
    }

    fn free(s: *Sink) ![]u8 {
        try s.buf.ensureUnusedCapacity(s.gpa, min_read);
        return s.buf.unusedCapacitySlice();
    }

    fn commit(s: *Sink, n: usize) !void {
        s.buf.items.len += n;
        if (s.spool) |sp| if (s.buf.items.len > sp.memory_limit) try s.flush(sp.dir);
    }

    fn flush(s: *Sink, dir: Io.Dir) !void {
        const f = s.file orelse try s.create(dir);
        try f.writePositionalAll(s.io, s.buf.items, s.written);
        s.hasher.update(s.buf.items);
        s.written += s.buf.items.len;
        s.buf.clearRetainingCapacity();
    }

    fn create(s: *Sink, dir: Io.Dir) !Io.File {
        var name_buf: [64]u8 = undefined;
        const id = spool_counter.fetchAdd(1, .monotonic);
        const name = std.fmt.bufPrint(&name_buf, "spool-{d}-{d}", .{ std.c.getpid(), id }) catch unreachable;
        const f = try dir.createFile(s.io, name, .{ .read = true, .exclusive = true });
        dir.deleteFile(s.io, name) catch |err| {
            f.close(s.io);
            return err;
        };
        s.file = f;
        return f;
    }

    fn finish(s: *Sink) !Stream {
        const f = s.file orelse return .{ .bytes = try s.buf.toOwnedSlice(s.gpa) };
        if (s.buf.items.len > 0) try s.flush(s.spool.?.dir);
        var hash: [32]u8 = undefined;
        s.hasher.final(&hash);
        s.file = null;
        return .{ .file = .{ .file = f, .digest = .{ .hash = hash, .size_bytes = s.written } } };
    }
};

var spool_counter: std.atomic.Value(u64) = .init(0);

pub fn closeFd(fd: posix.fd_t) void {
    if (supported) _ = posix.system.close(fd);
}

fn watch(io: Io, pid: posix.pid_t, group: bool, secs: u64, grace_s: u64, timed_out: *std.atomic.Value(bool)) void {
    io.sleep(.fromSeconds(@intCast(@min(secs, std.math.maxInt(i32)))), .awake) catch return;
    timed_out.store(true, .release);
    signal(pid, group, .TERM);
    io.sleep(.fromSeconds(@intCast(@min(grace_s, std.math.maxInt(i32)))), .awake) catch return;
    signal(pid, group, .KILL);
}

fn signal(pid: posix.pid_t, group: bool, sig: posix.SIG) void {
    if (!supported) return;
    posix.kill(if (group) -pid else pid, sig) catch {};
}

var live_groups: [256]std.atomic.Value(posix.pid_t) = @splat(.init(0));

fn register(pgid: posix.pid_t) ?usize {
    for (&live_groups, 0..) |*s, i| {
        if (s.cmpxchgStrong(0, pgid, .acq_rel, .monotonic) == null) return i;
    }
    return null;
}

fn unregister(slot: usize) void {
    live_groups[slot].store(0, .release);
}

pub fn installInterruptHandler() void {
    if (!supported) return;
    const act: posix.Sigaction = .{
        .handler = .{ .handler = onInterrupt },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESETHAND,
    };
    posix.sigaction(.INT, &act, null);
    posix.sigaction(.TERM, &act, null);
    posix.sigaction(.HUP, &act, null);
}

pub var clear_progress_on_interrupt: std.atomic.Value(bool) = .init(false);

fn onInterrupt(sig: posix.SIG) callconv(.c) void {
    killLiveGroups();
    if (clear_progress_on_interrupt.load(.monotonic)) _ = posix.system.write(posix.STDERR_FILENO, "\x1b[J", 3);
    posix.raise(sig) catch {};
}

fn killLiveGroups() void {
    for (&live_groups) |*s| {
        const pgid = s.load(.acquire);
        if (pgid != 0) signal(pgid, true, .KILL);
    }
}

test "run captures output and exit status within the limit" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    var res = try run(io, gpa, .{
        .argv = &.{ "/bin/sh", "-c", "echo out; echo err >&2; exit 3" },
        .cwd = "/",
        .environ_map = &env,
        .timeout_s = 60,
    });
    defer res.deinit(gpa);
    try std.testing.expect(!res.timed_out);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 3 }, res.term);
    try std.testing.expectEqualStrings("out\n", res.stdout);
    try std.testing.expectEqualStrings("err\n", res.stderr);
}

test "run kills the whole process group at the limit and keeps the output so far" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");

    const t0 = Io.Timestamp.now(io, .awake);
    var res = try run(io, gpa, .{
        .argv = &.{ "/bin/sh", "-c", "echo started; sleep 300 & echo $! > grandchild.pid; wait" },
        .cwd = dir,
        .environ_map = &env,
        .timeout_s = 1,
    });
    defer res.deinit(gpa);
    const elapsed_ns = t0.durationTo(Io.Timestamp.now(io, .awake)).nanoseconds;
    try std.testing.expect(res.timed_out);
    try std.testing.expectEqualStrings("started\n", res.stdout);
    try std.testing.expect(elapsed_ns < 30 * std.time.ns_per_s);

    const pid_text = try tmp.dir.readFileAlloc(io, "grandchild.pid", gpa, .limited(32));
    defer gpa.free(pid_text);
    const grandchild = try std.fmt.parseInt(posix.pid_t, std.mem.trim(u8, pid_text, " \n"), 10);
    var gone = false;
    for (0..100) |_| {
        posix.kill(grandchild, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
            error.ProcessNotFound => {
                gone = true;
                break;
            },
            else => return err,
        };
        if (isZombie(io, gpa, grandchild)) {
            gone = true;
            break;
        }
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    try std.testing.expect(gone);
}

test "run gives a wrapper's SIGTERM trap the grace period to print its log" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");

    var res = try run(io, gpa, .{
        .argv = &.{ "/bin/sh", "-c", "exec 3>&2 >log 2>&1; trap 'cat log >&3' EXIT; trap 'exit 143' TERM; echo logged; sleep 300" },
        .cwd = dir,
        .environ_map = &env,
        .timeout_s = 1,
    });
    defer res.deinit(gpa);
    try std.testing.expect(res.timed_out);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 143 }, res.term);
    try std.testing.expect(std.mem.startsWith(u8, res.stderr, "logged\n"));
}

test "run kills a group that ignores SIGTERM once the grace period passes" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");

    var res = try run(io, gpa, .{
        .argv = &.{ "/bin/sh", "-c", "trap '' TERM; echo stubborn; sleep 300" },
        .cwd = "/",
        .environ_map = &env,
        .timeout_s = 1,
        .grace_s = 1,
    });
    defer res.deinit(gpa);
    try std.testing.expect(res.timed_out);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .KILL }, res.term);
    try std.testing.expectEqualStrings("stubborn\n", res.stdout);
}

test "waitExited returns once the child exits and leaves it for wait to reap" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exit 7" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    var reaped = false;
    defer if (!reaped) child.kill(io);
    const pid = child.id.?;
    try waitExited(io, pid);
    try std.testing.expect(isZombie(io, gpa, pid));
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 7 }, try child.wait(io));
    reaped = true;
}

test "killLiveGroups kills every registered group, as the interrupt handler does" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var children: [2]std.process.Child = undefined;
    var slots: [2]usize = undefined;
    for (&children, &slots) |*c, *slot| {
        c.* = try std.process.spawn(io, .{
            .argv = &.{ "/bin/sh", "-c", "sleep 300 & wait" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .pgid = 0,
        });
        slot.* = register(c.id.?).?;
    }
    defer for (slots) |slot| unregister(slot);
    killLiveGroups();
    for (&children) |*c| {
        try std.testing.expectEqual(std.process.Child.Term{ .signal = .KILL }, try c.wait(io));
    }
}

test "runCaptured spools tens of MiB on both streams in bounded memory and keeps all of it" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");

    var peak: PeakAllocator = .{ .child = std.testing.allocator };
    const gpa = peak.allocator();
    const size = 40 * 1024 * 1024;
    var res = try runCaptured(io, gpa, .{
        .argv = &.{ "/bin/sh", "-c", "(yes out | head -c 41943040) & (yes err | head -c 41943040 >&2) & wait; exit 1" },
        .cwd = "/",
        .environ_map = &env,
        .timeout_s = 120,
    }, .{ .dir = tmp.dir });
    defer res.deinit(io, gpa);

    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, res.term);
    try std.testing.expect(peak.peak < 4 * default_memory_limit);
    for ([_]Stream{ res.stdout, res.stderr }, [_][]const u8{ "out\n", "err\n" }) |stream, line| {
        try std.testing.expect(stream == .file);
        try std.testing.expect(stream.file.digest.eql(repeatedDigest(line, size)));
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        const H = struct {
            h: *std.crypto.hash.sha2.Sha256,
            pub fn write(self: @This(), chunk: []const u8) !void {
                self.h.update(chunk);
            }
        };
        try stream.forEachChunk(io, H{ .h = &hasher });
        try std.testing.expectEqual(stream.file.digest.hash, hasher.finalResult());
    }
    try std.testing.expectEqual(@as(usize, 0), try countEntries(io, tmp.dir));
}

test "runCaptured keeps a stream under the memory limit in memory and leaves no spool file at a timeout" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");

    var res = try runCaptured(io, gpa, .{
        .argv = &.{ "/bin/sh", "-c", "head -c 100 /dev/zero | tr '\\0' x; echo small >&2; sleep 300" },
        .cwd = "/",
        .environ_map = &env,
        .timeout_s = 1,
        .grace_s = 1,
    }, .{ .dir = tmp.dir, .memory_limit = 64 });
    defer res.deinit(io, gpa);
    try std.testing.expect(res.timed_out);
    try std.testing.expect(res.stdout == .file);
    try std.testing.expectEqual(@as(u64, 100), res.stdout.len());
    try std.testing.expectEqualStrings("small\n", res.stderr.bytes);
    try std.testing.expectEqual(@as(usize, 0), try countEntries(io, tmp.dir));
}

test "runCaptured keeps a stream of exactly the memory limit in memory and spools one byte more" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");

    var res = try runCaptured(io, gpa, .{
        .argv = &.{ "/bin/sh", "-c", "head -c 64 /dev/zero; head -c 65 /dev/zero >&2" },
        .cwd = "/",
        .environ_map = &env,
    }, .{ .dir = tmp.dir, .memory_limit = 64 });
    defer res.deinit(io, gpa);
    try std.testing.expect(res.stdout == .bytes);
    try std.testing.expectEqual(@as(u64, 64), res.stdout.len());
    try std.testing.expect(res.stderr == .file);
    try std.testing.expect(res.stderr.file.digest.eql(.fromBytes(&@as([65]u8, @splat(0)))));
}

test "runCaptured with tee copies each stream to its own file as it runs and both to the log" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    const out = try tmp.dir.createFile(io, "out", .{ .read = true });
    defer out.close(io);
    const err = try tmp.dir.createFile(io, "err", .{ .read = true });
    defer err.close(io);
    const log = try tmp.dir.createFile(io, "log", .{ .read = true });
    defer log.close(io);

    var res = try runCaptured(io, gpa, .{
        .argv = &.{ "/bin/sh", "-c", "echo to-out; echo to-err >&2; exit 4" },
        .cwd = "/",
        .environ_map = &env,
        .stdio = .{ .tee = .{ .stdout = out, .stderr = err, .log = log } },
    }, null);
    defer res.deinit(io, gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 4 }, res.term);
    try std.testing.expectEqual(@as(u64, 0), res.stdout.len() + res.stderr.len());
    const out_text = try tmp.dir.readFileAlloc(io, "out", gpa, .limited(64));
    defer gpa.free(out_text);
    try std.testing.expectEqualStrings("to-out\n", out_text);
    const err_text = try tmp.dir.readFileAlloc(io, "err", gpa, .limited(64));
    defer gpa.free(err_text);
    try std.testing.expectEqualStrings("to-err\n", err_text);
    const log_text = try tmp.dir.readFileAlloc(io, "log", gpa, .limited(64));
    defer gpa.free(log_text);
    try std.testing.expectEqual(@as(usize, 14), log_text.len);
    try std.testing.expect(std.mem.indexOf(u8, log_text, "to-out\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, log_text, "to-err\n") != null);
}

test "runCaptured with tee keeps the order of stdout and stderr when both go to the same file" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    const both = try tmp.dir.createFile(io, "both", .{ .read = true });
    defer both.close(io);
    const dup_fd = std.c.dup(both.handle);
    try std.testing.expect(dup_fd >= 0);
    const both_again: Io.File = .{ .handle = dup_fd, .flags = .{ .nonblocking = false } };
    defer both_again.close(io);
    const log = try tmp.dir.createFile(io, "log", .{ .read = true });
    defer log.close(io);

    const script = "for i in 1 2 3 4 5 6 7 8; do echo out-$i; echo err-$i >&2; done";
    var res = try runCaptured(io, gpa, .{
        .argv = &.{ "/bin/sh", "-c", script },
        .cwd = "/",
        .environ_map = &env,
        .stdio = .{ .tee = .{ .stdout = both, .stderr = both_again, .log = log } },
    }, null);
    defer res.deinit(io, gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
    var expected: Io.Writer.Allocating = .init(gpa);
    defer expected.deinit();
    for (1..9) |i| try expected.writer.print("out-{d}\nerr-{d}\n", .{ i, i });
    for ([_][]const u8{ "both", "log" }) |name| {
        const text = try tmp.dir.readFileAlloc(io, name, gpa, .limited(1024));
        defer gpa.free(text);
        try std.testing.expectEqualStrings(expected.written(), text);
    }
}

test "runCaptured with tee copies tens of MiB in bounded memory" {
    if (!supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    const out = try tmp.dir.createFile(io, "out", .{ .read = true });
    defer out.close(io);
    const err = try tmp.dir.createFile(io, "err", .{ .read = true });
    defer err.close(io);
    const log = try tmp.dir.createFile(io, "log", .{ .read = true });
    defer log.close(io);

    var peak: PeakAllocator = .{ .child = std.testing.allocator };
    const gpa = peak.allocator();
    var res = try runCaptured(io, gpa, .{
        .argv = &.{ "/bin/sh", "-c", "(yes out | head -c 20971520) & (yes err | head -c 20971520 >&2) & wait" },
        .cwd = "/",
        .environ_map = &env,
        .timeout_s = 120,
        .stdio = .{ .tee = .{ .stdout = out, .stderr = err, .log = log } },
    }, null);
    defer res.deinit(io, gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
    try std.testing.expect(peak.peak < 4 * default_memory_limit);
    try std.testing.expectEqual(@as(u64, 20971520), (try out.stat(io)).size);
    try std.testing.expectEqual(@as(u64, 20971520), (try err.stat(io)).size);
    try std.testing.expectEqual(@as(u64, 2 * 20971520), (try log.stat(io)).size);
}

fn repeatedDigest(line: []const u8, size: u64) @import("../cas/digest.zig").Digest {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var left = size;
    while (left > 0) {
        const n = @min(left, line.len);
        hasher.update(line[0..n]);
        left -= n;
    }
    return .{ .hash = hasher.finalResult(), .size_bytes = size };
}

fn countEntries(io: Io, dir: Io.Dir) !usize {
    var n: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |_| n += 1;
    return n;
}

const PeakAllocator = struct {
    child: Allocator,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(self: *PeakAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn grow(self: *PeakAllocator, old: usize, new: usize) void {
        self.live = self.live - old + new;
        self.peak = @max(self.peak, self.live);
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, a, ra) orelse return null;
        self.grow(0, len);
        return p;
    }

    fn resize(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(mem, a, new_len, ra)) return false;
        self.grow(mem.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(mem, a, new_len, ra) orelse return null;
        self.grow(mem.len, new_len);
        return p;
    }

    fn free(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(mem, a, ra);
        self.grow(mem.len, 0);
    }
};

fn isZombie(io: Io, gpa: Allocator, pid: posix.pid_t) bool {
    var buf: [16]u8 = undefined;
    const pid_s = std.fmt.bufPrint(&buf, "{d}", .{pid}) catch return false;
    const res = std.process.run(gpa, io, .{ .argv = &.{ "/bin/ps", "-o", "stat=", "-p", pid_s } }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return std.mem.startsWith(u8, std.mem.trim(u8, res.stdout, " \n"), "Z");
}
