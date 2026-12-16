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
    bwrap_info: ?[2]posix.fd_t = null,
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
    const capture = opts.stdio == .capture;
    const own_group = supported and (capture or (opts.timeout_s != null and
        !(Io.File.stdin().isTty(io) catch false)));
    const tee: ?Tee = if (opts.stdio == .tee) opts.stdio.tee else null;
    const info_read: ?posix.fd_t = if (opts.bwrap_info) |fds| fds[0] else null;
    defer if (info_read) |fd| closeFd(fd);
    var inherit_fds: [2]posix.fd_t = undefined;
    var inherit_len: usize = 0;
    for ([_]?posix.fd_t{ opts.inherit_fd, if (opts.bwrap_info) |fds| fds[1] else null }) |fd| if (fd) |f| {
        inherit_fds[inherit_len] = f;
        inherit_len += 1;
    };
    const inherited = inherit_fds[0..inherit_len];

    var merged: ?[2]posix.fd_t = null;
    if (tee) |t| if (sameFile(io, t.stdout, t.stderr)) {
        merged = pipeCloexec() catch |err| {
            for (inherited) |fd| closeFd(fd);
            return err;
        };
    };
    defer if (merged) |fds| closeFd(fds[0]);
    const merged_write: std.process.SpawnOptions.StdIo = if (merged) |fds| .{ .file = .{ .handle = fds[1], .flags = .{ .nonblocking = false } } } else .pipe;
    const out_stdio: std.process.SpawnOptions.StdIo = if (capture) .pipe else if (tee != null) merged_write else .inherit;

    var inherit_buf: [2]Io.File = undefined;
    for (inherited, inherit_buf[0..inherited.len]) |fd, *f| f.* = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    const inherit: []const Io.File = inherit_buf[0..inherited.len];
    if (own_group) ensureLifeline();
    const spawned = if (capture and supported) spawnSession(gpa, opts, inherited) else spawnStd(io, .{
        .argv = opts.argv,
        .cwd = .{ .path = opts.cwd },
        .environ_map = opts.environ_map,
        .stdin = if (capture) .ignore else .inherit,
        .stdout = out_stdio,
        .stderr = out_stdio,
        .pgid = if (own_group) 0 else null,
        .inherit_files = inherit,
    });
    var child = spawned catch |err| {
        for (inherited) |fd| closeFd(fd);
        if (merged) |fds| closeFd(fds[1]);
        return err;
    };
    for (inherited) |fd| closeFd(fd);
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
        watchdog = try io.concurrent(watch, .{ io, pid, own_group, info_read, secs, opts.grace_s, &timed_out });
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

const atomic_cloexec = !builtin.os.tag.isDarwin();
var cloexec_window: std.c.pthread_mutex_t = .{};

fn pipeCloexec() ![2]posix.fd_t {
    if (atomic_cloexec) return Io.Threaded.pipe2(.{ .CLOEXEC = true });
    _ = std.c.pthread_mutex_lock(&cloexec_window);
    defer _ = std.c.pthread_mutex_unlock(&cloexec_window);
    return Io.Threaded.pipe2(.{ .CLOEXEC = true });
}

fn spawnStd(io: Io, options: std.process.SpawnOptions) !std.process.Child {
    if (atomic_cloexec) return std.process.spawn(io, options);
    _ = std.c.pthread_mutex_lock(&cloexec_window);
    defer _ = std.c.pthread_mutex_unlock(&cloexec_window);
    return std.process.spawn(io, options);
}

fn spawnSession(gpa: Allocator, opts: Options, inherited: []const posix.fd_t) !std.process.Child {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const argv = try arena.allocSentinel(?[*:0]const u8, opts.argv.len, null);
    for (opts.argv, argv) |arg, *p| p.* = (try arena.dupeSentinel(u8, arg, 0)).ptr;
    const envp = try opts.environ_map.createPosixBlock(arena, .{ .zig_progress_fd = -1 });
    const cwd = try arena.dupeSentinel(u8, opts.cwd, 0);
    const s = try spawnInSession(argv.ptr, envp.slice.ptr, cwd.ptr, inherited);
    return .{
        .id = s.pid,
        .thread_handle = {},
        .stdin = null,
        .stdout = .{ .handle = s.stdout, .flags = .{ .nonblocking = false } },
        .stderr = .{ .handle = s.stderr, .flags = .{ .nonblocking = false } },
        .request_resource_usage_statistics = false,
    };
}

const SessionChild = struct {
    pid: posix.pid_t,
    stdout: posix.fd_t,
    stderr: posix.fd_t,
};

const Argv = [*:null]const ?[*:0]const u8;

fn spawnInSession(argv: Argv, envp: Argv, cwd: [*:0]const u8, inherited: []const posix.fd_t) !SessionChild {
    const out = try pipeCloexec();
    errdefer for (out) |fd| closeFd(fd);
    const err = try pipeCloexec();
    errdefer for (err) |fd| closeFd(fd);

    var actions: SpawnBuf = undefined;
    try spawnCheck(posix_spawn_file_actions_init(&actions));
    defer _ = posix_spawn_file_actions_destroy(&actions);
    var attr: SpawnBuf = undefined;
    try spawnCheck(posix_spawnattr_init(&attr));
    defer _ = posix_spawnattr_destroy(&attr);

    try spawnCheck(posix_spawn_file_actions_addchdir_np(&actions, cwd));
    try spawnCheck(posix_spawn_file_actions_addopen(&actions, posix.STDIN_FILENO, "/dev/null", 0, 0));
    try spawnCheck(posix_spawn_file_actions_adddup2(&actions, out[1], posix.STDOUT_FILENO));
    try spawnCheck(posix_spawn_file_actions_adddup2(&actions, err[1], posix.STDERR_FILENO));
    var spare: posix.fd_t = 3;
    while (std.mem.indexOfScalar(posix.fd_t, inherited, spare) != null) spare += 1;
    for (inherited) |fd| {
        try spawnCheck(posix_spawn_file_actions_adddup2(&actions, fd, spare));
        try spawnCheck(posix_spawn_file_actions_adddup2(&actions, spare, fd));
        try spawnCheck(posix_spawn_file_actions_addclose(&actions, spare));
    }
    try spawnCheck(posix_spawnattr_setflags(&attr, spawn_setsid));

    var pid: posix.pid_t = undefined;
    try spawnCheck(posix_spawnp(&pid, argv[0].?, &actions, &attr, argv, envp));
    closeFd(out[1]);
    closeFd(err[1]);
    return .{ .pid = pid, .stdout = out[0], .stderr = err[0] };
}

fn spawnCheck(rc: c_int) std.process.SpawnError!void {
    if (rc == 0) return;
    return switch (@as(posix.E, @fromBackingInt(@intCast(rc)))) {
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .ACCES, .PERM => error.AccessDenied,
        .NOEXEC => error.InvalidExe,
        .ISDIR => error.IsDir,
        .TXTBSY => error.FileBusy,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOMEM, .AGAIN => error.SystemResources,
        .NAMETOOLONG => error.NameTooLong,
        .LOOP => error.SymLinkLoop,
        else => |e| posix.unexpectedErrno(e),
    };
}

const SpawnBuf = extern struct { bytes: [64]u64 };
const spawn_setsid: c_short = if (builtin.os.tag.isDarwin()) 0x400 | 0x4000 else 0x80;
extern "c" fn posix_spawn_file_actions_init(actions: *SpawnBuf) c_int;
extern "c" fn posix_spawn_file_actions_destroy(actions: *SpawnBuf) c_int;
extern "c" fn posix_spawn_file_actions_addchdir_np(actions: *SpawnBuf, path: [*:0]const u8) c_int;
extern "c" fn posix_spawn_file_actions_addopen(actions: *SpawnBuf, fd: posix.fd_t, path: [*:0]const u8, oflag: c_int, mode: posix.mode_t) c_int;
extern "c" fn posix_spawn_file_actions_adddup2(actions: *SpawnBuf, fd: posix.fd_t, newfd: posix.fd_t) c_int;
extern "c" fn posix_spawn_file_actions_addclose(actions: *SpawnBuf, fd: posix.fd_t) c_int;
extern "c" fn posix_spawnattr_init(attr: *SpawnBuf) c_int;
extern "c" fn posix_spawnattr_destroy(attr: *SpawnBuf) c_int;
extern "c" fn posix_spawnattr_setflags(attr: *SpawnBuf, flags: c_short) c_int;
extern "c" fn posix_spawnp(pid: *posix.pid_t, file: [*:0]const u8, actions: *const SpawnBuf, attr: *const SpawnBuf, argv: Argv, envp: Argv) c_int;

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
extern "c" fn fork() posix.pid_t;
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

fn watch(io: Io, pid: posix.pid_t, group: bool, bwrap_info: ?posix.fd_t, secs: u64, grace_s: u64, timed_out: *std.atomic.Value(bool)) void {
    io.sleep(.fromSeconds(@intCast(@min(secs, std.math.maxInt(i32)))), .awake) catch return;
    timed_out.store(true, .release);
    const sandbox = if (group) if (bwrap_info) |fd| readSandboxPid(fd) else null else null;
    signal(sandbox orelse pid, group, .TERM);
    io.sleep(.fromSeconds(@intCast(@min(grace_s, std.math.maxInt(i32)))), .awake) catch return;
    signal(pid, group, .KILL);
    if (sandbox) |s| signal(s, true, .KILL);
}

fn readSandboxPid(fd: posix.fd_t) ?posix.pid_t {
    if (!supported) return null;
    var fds: [1]posix.pollfd = .{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    const ready = posix.poll(&fds, 0) catch return null;
    if (ready == 0) return null;
    var buf: [256]u8 = undefined;
    const n = posix.system.read(fd, &buf, buf.len);
    if (n <= 0) return null;
    return parseChildPid(buf[0..@intCast(n)]);
}

fn parseChildPid(info: []const u8) ?posix.pid_t {
    const key = "\"child-pid\":";
    const at = std.mem.indexOf(u8, info, key) orelse return null;
    const rest = std.mem.trimStart(u8, info[at + key.len ..], " \t\n");
    const end = std.mem.indexOfNone(u8, rest, "0123456789") orelse rest.len;
    const pid = std.fmt.parseInt(posix.pid_t, rest[0..end], 10) catch return null;
    return if (pid > 0) pid else null;
}

fn signal(pid: posix.pid_t, group: bool, sig: posix.SIG) void {
    if (!supported) return;
    posix.kill(if (group) -pid else pid, sig) catch {};
}

const Groups = [256]std.atomic.Value(posix.pid_t);
var local_groups: Groups = @splat(.init(0));
var live_groups: std.atomic.Value(*Groups) = .init(&local_groups);

fn register(pgid: posix.pid_t) ?usize {
    for (live_groups.load(.acquire), 0..) |*s, i| {
        if (s.cmpxchgStrong(0, pgid, .acq_rel, .monotonic) == null) return i;
    }
    return null;
}

fn unregister(slot: usize) void {
    live_groups.load(.acquire)[slot].store(0, .release);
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
    for (live_groups.load(.acquire)) |*s| {
        const pgid = s.load(.acquire);
        if (pgid != 0) signal(pgid, true, .KILL);
    }
}

var lifeline_state: std.atomic.Value(enum(u8) { off, armed, starting, started }) = .init(.off);

var lifeline_pipe: [2]posix.fd_t = .{ -1, -1 };

pub fn enableLifeline() void {
    if (!supported) return;
    lifeline_pipe = pipeCloexec() catch return;
    lifeline_state.store(.armed, .release);
}

fn ensureLifeline() void {
    switch (lifeline_state.load(.acquire)) {
        .off, .started => return,
        .armed, .starting => {},
    }
    if (lifeline_state.cmpxchgStrong(.armed, .starting, .acq_rel, .acquire) == null) {
        _ = startLifeline() catch {};
        lifeline_state.store(.started, .release);
        return;
    }
    while (lifeline_state.load(.acquire) == .starting) std.Thread.yield() catch {};
}

fn startLifeline() !posix.pid_t {
    const page = try posix.mmap(null, @sizeOf(Groups), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
    const shared: *Groups = @ptrCast(page.ptr);
    for (shared, live_groups.load(.acquire)) |*to, *from| to.store(from.load(.acquire), .release);
    live_groups.store(shared, .release);
    return forkLifeline();
}

fn forkLifeline() !posix.pid_t {
    const fds = lifeline_pipe;
    if (fds[0] < 0) return error.LifelineNotEnabled;
    lifeline_pipe = .{ -1, -1 };
    const pid = fork();
    if (pid == 0) lifeline(fds[0]);
    closeFd(fds[0]);
    if (pid < 0) {
        closeFd(fds[1]);
        return error.SystemResources;
    }
    return pid;
}

fn lifeline(read_fd: posix.fd_t) noreturn {
    _ = std.c.setsid();
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    for ([_]posix.SIG{ .INT, .TERM, .HUP, .QUIT, .PIPE }) |sig| posix.sigaction(sig, &ignore, null);
    if (read_fd != 0 and std.c.dup2(read_fd, 0) != 0) std.c._exit(1);
    closeFrom(1);
    var buf: [64]u8 = undefined;
    while (true) {
        const n = posix.system.read(0, &buf, buf.len);
        if (n == 0) break;
        if (n < 0 and std.c.errno(n) != .INTR) std.c._exit(1);
    }
    killLiveGroups();
    std.c._exit(0);
}

fn closeFrom(first: posix.fd_t) void {
    if (builtin.os.tag == .linux and std.os.linux.close_range(first, std.math.maxInt(posix.fd_t), .{ .UNSHARE = false, .CLOEXEC = false }) == 0) return;
    const limit = posix.getrlimit(.NOFILE) catch return;
    const last: posix.fd_t = @intCast(@min(limit.cur, 65536));
    var fd = first;
    while (fd < last) : (fd += 1) _ = std.c.close(fd);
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

test "runCaptured starts a captured action without a limit as the leader of its own group" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    var res = try run(io, gpa, .{
        .argv = &.{ "/bin/sh", "-c", "echo $$; ps -o pgid= -p $$" },
        .cwd = "/",
        .environ_map = &env,
    });
    defer res.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
    var lines = std.mem.tokenizeAny(u8, res.stdout, " \n");
    const pid = lines.next().?;
    try std.testing.expectEqualStrings(pid, lines.next().?);
}

test "runCaptured keeps the inherited descriptor open in the action" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    const fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer closeFd(fds[0]);
    var script_buf: [64]u8 = undefined;
    const script = try std.fmt.bufPrint(&script_buf, "echo through >/dev/fd/{d}", .{fds[1]});
    var res = try run(io, gpa, .{
        .argv = &.{ "/bin/sh", "-c", script },
        .cwd = "/",
        .environ_map = &env,
        .inherit_fd = fds[1],
    });
    defer res.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
    var buf: [64]u8 = undefined;
    const n = posix.system.read(fds[0], &buf, buf.len);
    try std.testing.expectEqualStrings("through\n", buf[0..@intCast(n)]);
}

test "a captured action on Darwin does not inherit a descriptor left without close-on-exec" {
    if (!builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    var fds: [2]posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer for (fds) |fd| closeFd(fd);
    var script_buf: [96]u8 = undefined;
    const script = try std.fmt.bufPrint(&script_buf, "if (: >&{d}) 2>/dev/null; then echo inherited; else echo closed; fi", .{fds[1]});
    var res = try run(io, gpa, .{
        .argv = &.{ "/bin/sh", "-c", script },
        .cwd = "/",
        .environ_map = &env,
    });
    defer res.deinit(gpa);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
    try std.testing.expectEqualStrings("closed\n", res.stdout);
}

test "a captured action cannot open the controlling terminal of the process that starts it" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const no_ctty: posix.O = .{ .ACCMODE = .RDWR, .NOCTTY = true };
    const master = posix_openpt(@bitCast(no_ctty));
    if (master < 0) return error.SkipZigTest;
    defer closeFd(master);
    if (grantpt(master) != 0 or unlockpt(master) != 0) return error.SkipZigTest;
    const slave = try gpa.dupeSentinel(u8, std.mem.span(ptsname(master) orelse return error.SkipZigTest), 0);
    defer gpa.free(slave);

    const probe: [3:null]?[*:0]const u8 = .{ "/bin/sh", "-c", "exec 3</dev/tty" };
    const envp: [1:null]?[*:0]const u8 = .{"PATH=/usr/bin:/bin"};
    const pid = fork();
    if (pid == 0) std.c._exit(probeTty(slave.ptr, &probe, &envp));
    try std.testing.expect(pid > 0);
    try std.testing.expectEqual(@as(u8, 0), exitCode(pid));
}

fn probeTty(slave: [*:0]const u8, probe: Argv, envp: Argv) u8 {
    if (std.c.setsid() < 0) return 10;
    const rw: posix.O = .{ .ACCMODE = .RDWR };
    const tty = std.c.open(slave, rw);
    if (tty < 0) return 11;
    if (std.c.ioctl(tty, tiocsctty, @as(c_int, 0)) != 0) return 12;
    const own = std.c.open("/dev/tty", rw);
    if (own < 0) return 13;
    _ = std.c.close(own);

    var attached: posix.pid_t = undefined;
    var empty: SpawnBuf = undefined;
    var no_attr: SpawnBuf = undefined;
    if (posix_spawn_file_actions_init(&empty) != 0 or posix_spawnattr_init(&no_attr) != 0) return 14;
    if (posix_spawnp(&attached, probe[0].?, &empty, &no_attr, probe, envp) != 0) return 15;
    if (exitCode(attached) != 0) return 16;

    const detached = spawnInSession(probe, envp, "/", &.{}) catch return 17;
    const code = exitCode(detached.pid);
    closeFd(detached.stdout);
    closeFd(detached.stderr);
    if (code == 0 or code == 255) return 18;
    return 0;
}

fn exitCode(pid: posix.pid_t) u8 {
    var status: c_int = 0;
    if (std.c.waitpid(pid, &status, 0) != pid) return 255;
    const s: u32 = @bitCast(status);
    if (s & 0x7f != 0) return 255;
    return @intCast((s >> 8) & 0xff);
}

const tiocsctty: c_int = if (builtin.os.tag.isDarwin()) 0x20007461 else 0x540E;
extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;

test "parseChildPid reads the sandbox's pid from bwrap's info, even before the rest of it arrives" {
    try std.testing.expectEqual(@as(?posix.pid_t, 4242), parseChildPid("{\n    \"child-pid\": 4242,\n    \"ipc-namespace\": 4026532\n}\n"));
    try std.testing.expectEqual(@as(?posix.pid_t, 17), parseChildPid("{\n    \"child-pid\": 17"));
    try std.testing.expectEqual(@as(?posix.pid_t, null), parseChildPid(""));
    try std.testing.expectEqual(@as(?posix.pid_t, null), parseChildPid("{\n    \"child-pid\": 0"));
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

test "the lifeline SIGKILLs a captured action and its child once the process that started them is SIGKILLed" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);

    const starter = try forkStarter(dir, .registered);
    defer reapStarter(starter.pid);
    const action = try readPidFile(io, gpa, tmp.dir, "action.pid");
    defer signal(action, true, .KILL);
    const grandchild = try readPidFile(io, gpa, tmp.dir, "grandchild.pid");
    const helper = try readPidFile(io, gpa, tmp.dir, "helper.pid");
    defer signal(helper, false, .KILL);

    signal(starter.pid, false, .KILL);
    try std.testing.expect(try goneWithin(io, gpa, action, 10));
    try std.testing.expect(try goneWithin(io, gpa, grandchild, 10));
    try std.testing.expect(!try goneWithin(io, gpa, helper, 0));
}

test "the lifeline sees its pipe close with Sindri's children still running, and holds none of Sindri's descriptors" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);

    const starter = try forkStarter(dir, .unregistered);
    defer reapStarter(starter.pid);
    const action = try readPidFile(io, gpa, tmp.dir, "action.pid");
    defer signal(action, true, .KILL);
    const helper = try readPidFile(io, gpa, tmp.dir, "helper.pid");
    defer signal(helper, false, .KILL);

    signal(starter.pid, false, .KILL);
    try std.testing.expect(try goneWithin(io, gpa, starter.lifeline, 10));
    try std.testing.expect(!try goneWithin(io, gpa, action, 0));
    try std.testing.expect(!try goneWithin(io, gpa, helper, 0));
}

const Starter = struct { pid: posix.pid_t, lifeline: posix.pid_t };
const StarterMode = enum { registered, unregistered };

fn forkStarter(dir: []const u8, mode: StarterMode) !Starter {
    const report = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer closeFd(report[0]);
    const pid = fork();
    if (pid == 0) {
        closeFd(report[0]);
        std.c._exit(runStarter(dir, mode, report[1]));
    }
    closeFd(report[1]);
    if (pid < 0) return error.SystemResources;
    errdefer reapStarter(pid);
    var lifeline_pid: posix.pid_t = 0;
    const n = posix.system.read(report[0], std.mem.asBytes(&lifeline_pid), @sizeOf(posix.pid_t));
    if (n != @sizeOf(posix.pid_t)) return error.StarterFailed;
    var fds: [1]posix.pollfd = .{.{ .fd = report[0], .events = posix.POLL.IN, .revents = 0 }};
    if (try posix.poll(&fds, 10_000) == 0) return error.ReportPipeHeldOpen;
    var rest: [1]u8 = undefined;
    if (posix.system.read(report[0], &rest, rest.len) != 0) return error.StarterFailed;
    return .{ .pid = pid, .lifeline = lifeline_pid };
}

fn reapStarter(pid: posix.pid_t) void {
    signal(pid, false, .KILL);
    _ = exitCode(pid);
}

fn runStarter(dir: []const u8, mode: StarterMode, report: posix.fd_t) u8 {
    enableLifeline();
    const lifeline_pid: posix.pid_t = switch (mode) {
        .registered => 0,
        .unregistered => startLifeline() catch return 10,
    };
    if (posix.system.write(report, std.mem.asBytes(&lifeline_pid), @sizeOf(posix.pid_t)) != @sizeOf(posix.pid_t)) return 11;
    closeFd(report);
    const gpa = std.heap.page_allocator;
    var threaded: Io.Threaded = .init(gpa, .{});
    const io = threaded.io();
    var env = std.process.Environ.Map.init(gpa);
    env.put("PATH", "/usr/bin:/bin") catch return 12;
    _ = std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "echo $$ > helper.tmp && mv helper.tmp helper.pid && exec sleep 60" },
        .cwd = .{ .path = dir },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return 13;
    const script = "sleep 60 & echo $! > grandchild.pid; echo $$ > action.tmp && mv action.tmp action.pid; wait";
    switch (mode) {
        .registered => _ = runCaptured(io, gpa, .{ .argv = &.{ "/bin/sh", "-c", script }, .cwd = dir, .environ_map = &env }, null) catch return 14,
        .unregistered => {
            const argv: [3:null]?[*:0]const u8 = .{ "/bin/sh", "-c", script };
            const envp: [1:null]?[*:0]const u8 = .{"PATH=/usr/bin:/bin"};
            const cwd = gpa.dupeSentinel(u8, dir, 0) catch return 15;
            _ = spawnInSession(&argv, &envp, cwd.ptr, &.{}) catch return 16;
            while (true) io.sleep(.fromSeconds(60), .awake) catch return 17;
        },
    }
    return 18;
}

fn readPidFile(io: Io, gpa: Allocator, dir: Io.Dir, name: []const u8) !posix.pid_t {
    for (0..200) |_| {
        const text = dir.readFileAlloc(io, name, gpa, .limited(32)) catch |err| switch (err) {
            error.FileNotFound => {
                try io.sleep(.fromMilliseconds(50), .awake);
                continue;
            },
            else => return err,
        };
        defer gpa.free(text);
        return std.fmt.parseInt(posix.pid_t, std.mem.trim(u8, text, " \n"), 10);
    }
    return error.Timeout;
}

fn goneWithin(io: Io, gpa: Allocator, pid: posix.pid_t, secs: u64) !bool {
    var tries = secs * 20 + 1;
    while (tries > 0) : (tries -= 1) {
        posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
            error.ProcessNotFound => return true,
            else => return err,
        };
        if (isZombie(io, gpa, pid)) return true;
        if (tries > 1) try io.sleep(.fromMilliseconds(50), .awake);
    }
    return false;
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
