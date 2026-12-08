const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const events = @import("events.zig");
const Digest = @import("../cas/digest.zig").Digest;

pub const schema_version = 1;

pub const SkipReason = enum { dependency_failed, incompatible };

pub const Counts = struct {
    total: u64 = 0,
    cached: u64 = 0,
    executed: u64 = 0,
    failed: u64 = 0,
    skipped: u64 = 0,
    incompatible: u64 = 0,
};

pub const InvocationStarted = struct {
    command: []const u8,
    args: []const []const u8,
    cwd: ?[]const u8,
    workspace: ?[]const u8,
    start_unix_ms: i64,
    sindri: struct { executable_sha256: ?[]const u8 },
};

pub const RunStepFinished = struct {
    target: []const u8,
    attempt: u32,
    exit_code: ?i32,
    timed_out: bool,
    duration_ms: u64,
    log: ?[]const u8 = null,
};

pub const TestResult = struct {
    target: []const u8,
    status: []const u8,
    cached: bool,
    exit_code: ?i32,
    log: ?[]const u8,
    attempt_logs: []const ?[]const u8,
};

pub const SyncResult = struct {
    files: usize,
    changes: usize,
    check: bool,
};

const Blob = struct {
    digest: Digest,

    pub fn jsonStringify(self: Blob, s: *Stringify) Stringify.Error!void {
        const hex = self.digest.toHex();
        try s.beginObject();
        try s.objectField("hash");
        try s.write(@as([]const u8, &hex));
        try s.objectField("size");
        try s.write(self.digest.size_bytes);
        try s.endObject();
    }
};

fn blob(d: ?Digest) ?Blob {
    return if (d) |digest| .{ .digest = digest } else null;
}

pub fn actionTarget(id: []const u8) []const u8 {
    const hash = std.mem.lastIndexOfScalar(u8, id, '#') orelse return id;
    return id[0..hash];
}

pub fn millis(ns: anytype) u64 {
    return @intCast(@divTrunc(@max(ns, 0), std.time.ns_per_ms));
}

pub const Log = struct {
    gpa: Allocator,
    io: Io,
    origin_ns: i96,
    sink: *Io.Writer,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    pending: std.ArrayList(u8) = .empty,
    seq: u64 = 0,
    counts: Counts = .{},
    closed: bool = false,
    dropped: usize = 0,
    write_failed: bool = false,
    task: ?Io.Future(void) = null,
    clock: *const fn (io: Io) i96 = monotonicNow,

    pub fn init(gpa: Allocator, io: Io, origin_ns: i96, sink: *Io.Writer) Log {
        return .{ .gpa = gpa, .io = io, .origin_ns = origin_ns, .sink = sink };
    }

    pub fn start(self: *Log) void {
        self.task = self.io.concurrent(drainLoop, .{self}) catch null;
    }

    pub fn finish(self: *Log) error{WriteFailed}!void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        self.cond.signal(self.io);
        self.mutex.unlock(self.io);
        if (self.task) |*t| {
            t.await(self.io);
            self.task = null;
        }
        self.drainNow();
        if (self.write_failed) return error.WriteFailed;
    }

    pub fn deinit(self: *Log) void {
        self.pending.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn listener(self: *Log) events.Listener {
        return .{ .ptr = self, .onActionFn = onAction };
    }

    pub fn invocationStarted(self: *Log, fields: InvocationStarted) void {
        self.emit("invocation_started", fields);
    }

    pub fn targetsSelected(self: *Log, targets: []const []const u8) void {
        self.emit("targets_selected", .{ .targets = targets });
    }

    pub fn runStepStarted(self: *Log, target: []const u8, attempt: u32) void {
        self.emit("run_step_started", .{ .target = target, .attempt = attempt });
    }

    pub fn runStepFinished(self: *Log, fields: RunStepFinished) void {
        self.emit("run_step_finished", fields);
    }

    pub fn runStepSkipped(self: *Log, target: []const u8, reason: SkipReason) void {
        self.emit("run_step_skipped", .{ .target = target, .reason = reason });
    }

    pub fn testResult(self: *Log, fields: TestResult) void {
        self.emit("test_result", fields);
    }

    pub fn syncResult(self: *Log, fields: SyncResult) void {
        self.emit("sync_result", fields);
    }

    pub fn invocationFinished(self: *Log, exit_code: u8, err: ?anyerror) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const now = self.clock(self.io);
        self.append("invocation_finished", now, .{
            .exit_code = exit_code,
            .@"error" = if (err) |e| @errorName(e) else null,
            .duration_ms = millis(now - self.origin_ns),
            .actions = self.counts,
        });
    }

    fn onAction(ptr: *anyopaque, event: events.ActionEvent) void {
        const self: *Log = @ptrCast(@alignCast(ptr));
        switch (event) {
            .begin => |b| self.emit("actions_planned", .{ .count = b.total }),
            .started => |s| self.emit("action_started", .{ .action = s.label, .target = actionTarget(s.label) }),
            .retrying => |r| self.emit("action_retrying", .{
                .action = r.label,
                .target = actionTarget(r.label),
                .attempt = r.attempt - 1,
                .attempts = r.attempts,
                .log = r.log,
            }),
            .finished => |f| switch (f.outcome) {
                .skipped, .incompatible => self.emit("action_skipped", .{
                    .action = f.label,
                    .target = actionTarget(f.label),
                    .reason = if (f.outcome == .skipped) SkipReason.dependency_failed else SkipReason.incompatible,
                }),
                .succeeded, .cached, .failed, .timed_out => self.emit("action_finished", .{
                    .action = f.label,
                    .target = actionTarget(f.label),
                    .outcome = f.outcome,
                    .attempt = f.attempt,
                    .cache = f.cache,
                    .executed = f.executed,
                    .duration_ms = millis(f.duration_ns),
                    .exit_code = f.exit_code,
                    .signal = f.signal,
                    .stdout = blob(f.stdout),
                    .stderr = blob(f.stderr),
                    .log = f.log,
                }),
            },
            .stage => {},
        }
    }

    fn count(self: *Log, comptime name: []const u8, fields: anytype) void {
        if (comptime std.mem.eql(u8, name, "action_finished")) {
            self.counts.total += 1;
            switch (fields.outcome) {
                .cached => self.counts.cached += 1,
                .succeeded => self.counts.executed += 1,
                .failed, .timed_out => {
                    self.counts.executed += 1;
                    self.counts.failed += 1;
                },
                .skipped, .incompatible => {},
            }
        } else if (comptime std.mem.eql(u8, name, "action_skipped")) {
            self.counts.total += 1;
            switch (fields.reason) {
                .dependency_failed => self.counts.skipped += 1,
                .incompatible => self.counts.incompatible += 1,
            }
        }
    }

    pub fn emit(self: *Log, comptime name: []const u8, fields: anytype) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.count(name, fields);
        self.append(name, self.clock(self.io), fields);
    }

    fn append(self: *Log, comptime name: []const u8, now: i96, fields: anytype) void {
        if (self.closed) return;
        const mark = self.pending.items.len;
        var out: Io.Writer.Allocating = .fromArrayList(self.gpa, &self.pending);
        encode(&out.writer, self.seq, millis(now - self.origin_ns), name, fields) catch {
            self.pending = out.toArrayList();
            self.pending.shrinkRetainingCapacity(mark);
            self.dropped += 1;
            return;
        };
        self.pending = out.toArrayList();
        self.seq += 1;
        if (self.task == null) {
            self.writeBatch(self.pending.items);
            self.pending.clearRetainingCapacity();
        } else {
            self.cond.signal(self.io);
        }
    }

    fn drainLoop(self: *Log) void {
        var batch: std.ArrayList(u8) = .empty;
        defer batch.deinit(self.gpa);
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.pending.items.len == 0 and !self.closed) self.cond.waitUncancelable(self.io, &self.mutex);
            std.mem.swap(std.ArrayList(u8), &self.pending, &batch);
            const closed = self.closed;
            self.mutex.unlock(self.io);
            if (batch.items.len > 0) self.writeBatch(batch.items);
            batch.clearRetainingCapacity();
            if (closed) return;
        }
    }

    fn drainNow(self: *Log) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.pending.items.len > 0) self.writeBatch(self.pending.items);
        self.pending.clearRetainingCapacity();
    }

    fn writeBatch(self: *Log, bytes: []const u8) void {
        if (self.write_failed) return;
        self.sink.writeAll(bytes) catch {
            self.write_failed = true;
            return;
        };
        self.sink.flush() catch {
            self.write_failed = true;
        };
    }
};

fn monotonicNow(io: Io) i96 {
    return Io.Timestamp.now(io, .awake).nanoseconds;
}

pub fn encode(w: *Io.Writer, seq: u64, time_ms: u64, comptime name: []const u8, fields: anytype) Io.Writer.Error!void {
    var s: Stringify = .{ .writer = w };
    try s.beginObject();
    try s.objectField("v");
    try s.write(schema_version);
    try s.objectField("seq");
    try s.write(seq);
    try s.objectField("time_ms");
    try s.write(time_ms);
    try s.objectField("event");
    try s.write(name);
    const T = @TypeOf(fields);
    inline for (@typeInfo(T).@"struct".field_names) |field| {
        try s.objectField(field);
        try s.write(@field(fields, field));
    }
    try s.endObject();
    try w.writeByte('\n');
}

pub fn fileSha256(io: Io, path: []const u8) ![Digest.hex_len]u8 {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &buf);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    while (true) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        hasher.update(chunk);
        reader.interface.toss(chunk.len);
    }
    return Digest.hashToHex(hasher.finalResult());
}

fn testClock(io: Io) i96 {
    _ = io;
    return 0;
}

fn collect(gpa: Allocator, io: Io, threaded: bool, body: *const fn (*Log) void) ![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var log: Log = .init(gpa, io, 0, &out.writer);
    defer log.deinit();
    log.clock = testClock;
    if (threaded) log.start();
    body(&log);
    try log.finish();
    return out.toOwnedSlice();
}

fn sampleBuild(log: *Log) void {
    log.targetsSelected(&.{ "//a:ok", "//a:bad" });
    const l = log.listener();
    l.emit(.{ .begin = .{ .total = 3 } });
    l.emit(.{ .started = .{ .slot = 0, .label = "//a:ok#0" } });
    l.emit(.{ .finished = .{ .slot = 0, .outcome = .cached, .label = "//a:ok#0", .cache = .remote, .exit_code = 0, .stdout = Digest.fromBytes("") } });
    l.emit(.{ .started = .{ .slot = 0, .label = "//a:bad#0" } });
    l.emit(.{ .retrying = .{ .slot = 0, .attempt = 2, .attempts = 2, .label = "//a:bad#0", .log = "/w/.sindri/logs/a+bad=0.attempt-1.log" } });
    l.emit(.{ .finished = .{ .slot = 0, .outcome = .failed, .attempt = 2, .label = "//a:bad#0", .executed = .local, .duration_ns = 2_500_000, .exit_code = 3 } });
    l.emit(.{ .finished = .{ .slot = null, .outcome = .skipped, .label = "//a:after#0" } });
    l.emit(.{ .stage = .{ .slot = 0, .stage = .queued } });
    log.invocationFinished(1, error.BuildFailed);
}

test "action events become one JSON line each, in order, with the action counts at the end" {
    const gpa = std.testing.allocator;
    const stream = try collect(gpa, std.testing.io, false, sampleBuild);
    defer gpa.free(stream);
    try std.testing.expectEqualStrings(
        \\{"v":1,"seq":0,"time_ms":0,"event":"targets_selected","targets":["//a:ok","//a:bad"]}
        \\{"v":1,"seq":1,"time_ms":0,"event":"actions_planned","count":3}
        \\{"v":1,"seq":2,"time_ms":0,"event":"action_started","action":"//a:ok#0","target":"//a:ok"}
        \\{"v":1,"seq":3,"time_ms":0,"event":"action_finished","action":"//a:ok#0","target":"//a:ok","outcome":"cached","attempt":1,"cache":"remote","executed":null,"duration_ms":0,"exit_code":0,"signal":null,"stdout":{"hash":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855","size":0},"stderr":null,"log":null}
        \\{"v":1,"seq":4,"time_ms":0,"event":"action_started","action":"//a:bad#0","target":"//a:bad"}
        \\{"v":1,"seq":5,"time_ms":0,"event":"action_retrying","action":"//a:bad#0","target":"//a:bad","attempt":1,"attempts":2,"log":"/w/.sindri/logs/a+bad=0.attempt-1.log"}
        \\{"v":1,"seq":6,"time_ms":0,"event":"action_finished","action":"//a:bad#0","target":"//a:bad","outcome":"failed","attempt":2,"cache":null,"executed":"local","duration_ms":2,"exit_code":3,"signal":null,"stdout":null,"stderr":null,"log":null}
        \\{"v":1,"seq":7,"time_ms":0,"event":"action_skipped","action":"//a:after#0","target":"//a:after","reason":"dependency_failed"}
        \\{"v":1,"seq":8,"time_ms":0,"event":"invocation_finished","exit_code":1,"error":"BuildFailed","duration_ms":0,"actions":{"total":3,"cached":1,"executed":1,"failed":1,"skipped":1,"incompatible":0}}
        \\
    , stream);
}

test "the writer task writes the same stream as writing inline" {
    const gpa = std.testing.allocator;
    const inline_stream = try collect(gpa, std.testing.io, false, sampleBuild);
    defer gpa.free(inline_stream);
    const threaded_stream = try collect(gpa, std.testing.io, true, sampleBuild);
    defer gpa.free(threaded_stream);
    try std.testing.expectEqualStrings(inline_stream, threaded_stream);
}

fn concurrentEmitters(log: *Log) void {
    const Emitter = struct {
        fn run(l: *Log, slot: usize) void {
            var label_buf: [32]u8 = undefined;
            for (0..200) |i| {
                const label = std.fmt.bufPrint(&label_buf, "//p{d}:t#{d}", .{ slot, i }) catch unreachable;
                l.listener().emit(.{ .started = .{ .slot = slot, .label = label } });
                l.listener().emit(.{ .finished = .{ .slot = slot, .outcome = .succeeded, .label = label } });
            }
        }
    };
    var group: Io.Group = .init;
    for (0..4) |slot| group.concurrent(log.io, Emitter.run, .{ log, slot }) catch Emitter.run(log, slot);
    group.await(log.io) catch {};
    log.invocationFinished(0, null);
}

test "events emitted from several threads arrive whole, numbered without gaps" {
    const gpa = std.testing.allocator;
    const stream = try collect(gpa, std.testing.io, true, concurrentEmitters);
    defer gpa.free(stream);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, stream, "\n"), '\n');
    var expected: u64 = 0;
    while (lines.next()) |line| : (expected += 1) {
        const parsed = try std.json.parseFromSlice(struct { v: u32, seq: u64, event: []const u8 }, gpa, line, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try std.testing.expectEqual(expected, parsed.value.seq);
    }
    try std.testing.expectEqual(@as(u64, 4 * 200 * 2 + 1), expected);
    try std.testing.expect(std.mem.endsWith(u8, stream, "\"actions\":{\"total\":800,\"cached\":0,\"executed\":800,\"failed\":0,\"skipped\":0,\"incompatible\":0}}\n"));
}

test "a sink that fails stops the writes and fails finish, and emitting stays safe" {
    const gpa = std.testing.allocator;
    var buf: [8]u8 = undefined;
    var fixed: Io.Writer = .fixed(&buf);
    var log: Log = .init(gpa, std.testing.io, 0, &fixed);
    defer log.deinit();
    log.start();
    log.targetsSelected(&.{"//a:a"});
    log.invocationFinished(0, null);
    try std.testing.expectError(error.WriteFailed, log.finish());
}
