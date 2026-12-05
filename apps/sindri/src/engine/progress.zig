const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Node = std.Progress.Node;
const events = @import("events.zig");
const process_group = @import("process_group.zig");

pub const Phase = enum(u8) { none, load, analysis, execute, @"test", sync };

pub const max_slots = 64;
const max_label = Node.max_name_len;
const label_words = (max_label + 7) / 8;
const tick: Io.Duration = .fromMilliseconds(100);
const suffix_room = 24;
const max_worker = 32;
const worker_words = max_worker / 8;
pub const max_counted_slots = 1024;
const Stage = events.Stage;
const stage_count = @typeInfo(Stage).@"enum".field_names.len;

pub fn wanted(no_progress_flag: bool, ci: bool, no_progress_env: ?[]const u8) bool {
    if (no_progress_flag or ci) return false;
    const v = no_progress_env orelse return true;
    return v.len == 0 or std.mem.eql(u8, v, "0");
}

pub const Counts = struct {
    total: usize = 0,
    completed: usize = 0,
    cached: usize = 0,
    failed: usize = 0,
    flaky: usize = 0,
    queued: usize = 0,
    executing: usize = 0,
};

pub const SlotView = struct {
    run: u32,
    attempt: u32,
    attempts: u32,
    len: usize,
    buf: [label_words * 8]u8,
    stage: ?Stage = null,
    worker_len: usize = 0,
    worker_buf: [max_worker]u8 = undefined,

    pub fn label(self: *const SlotView) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn worker(self: *const SlotView) []const u8 {
        return self.worker_buf[0..self.worker_len];
    }
};

pub const Placement = enum { direct, executing, hidden };

pub fn placement(view: *const SlotView) Placement {
    const stage = view.stage orelse return .direct;
    return if (stage == .executing) .executing else .hidden;
}

pub fn stageName(stage: Stage) []const u8 {
    return switch (stage) {
        .cache_check => "cache check",
        .uploading => "uploading",
        .queued => "queued",
        .executing => "executing",
    };
}

pub const Snapshot = struct {
    phase: Phase,
    phase_done: usize,
    phase_total: usize,
    counts: Counts,
    stages: [stage_count]usize,
    slots: [max_slots]?SlotView,
};

const Slot = struct {
    seq: std.atomic.Value(u32) = .init(0),
    run: std.atomic.Value(u32) = .init(0),
    busy: std.atomic.Value(bool) = .init(false),
    attempt: std.atomic.Value(u32) = .init(1),
    attempts: std.atomic.Value(u32) = .init(1),
    len: std.atomic.Value(u32) = .init(0),
    words: [label_words]std.atomic.Value(u64) = @splat(.init(0)),
    stage: std.atomic.Value(u8) = .init(0),
    worker_len: std.atomic.Value(u32) = .init(0),
    worker_words: [worker_words]std.atomic.Value(u64) = @splat(.init(0)),
    pipe: std.atomic.Value(u64) = .init(ChildPipe.empty),

    fn start(self: *Slot, label: []const u8) void {
        _ = self.seq.fetchAdd(1, .seq_cst);
        self.len.store(@intCast(storeWords(&self.words, label)), .seq_cst);
        self.stage.store(0, .seq_cst);
        self.worker_len.store(0, .seq_cst);
        self.attempt.store(1, .seq_cst);
        self.attempts.store(1, .seq_cst);
        _ = self.run.fetchAdd(1, .seq_cst);
        self.busy.store(true, .seq_cst);
        _ = self.seq.fetchAdd(1, .seq_cst);
    }

    fn retry(self: *Slot, attempt: u32, attempts: u32) void {
        _ = self.seq.fetchAdd(1, .seq_cst);
        self.stage.store(0, .seq_cst);
        self.worker_len.store(0, .seq_cst);
        self.attempt.store(attempt, .seq_cst);
        self.attempts.store(attempts, .seq_cst);
        _ = self.seq.fetchAdd(1, .seq_cst);
    }

    fn setStage(self: *Slot, stage: Stage, worker: []const u8) void {
        _ = self.seq.fetchAdd(1, .seq_cst);
        self.worker_len.store(@intCast(storeWords(&self.worker_words, worker)), .seq_cst);
        self.stage.store(@as(u8, @backingInt(stage)) + 1, .seq_cst);
        _ = self.seq.fetchAdd(1, .seq_cst);
    }

    fn finish(self: *Slot) void {
        _ = self.seq.fetchAdd(1, .seq_cst);
        self.busy.store(false, .seq_cst);
        _ = self.seq.fetchAdd(1, .seq_cst);
    }

    fn read(self: *const Slot) ?SlotView {
        for (0..4) |_| {
            const before = self.seq.load(.seq_cst);
            if (before % 2 == 1) continue;
            const busy = self.busy.load(.seq_cst);
            var view: SlotView = .{
                .run = self.run.load(.seq_cst),
                .attempt = self.attempt.load(.seq_cst),
                .attempts = self.attempts.load(.seq_cst),
                .len = self.len.load(.seq_cst),
                .buf = undefined,
                .worker_len = self.worker_len.load(.seq_cst),
            };
            loadWords(&view.buf, &self.words);
            loadWords(&view.worker_buf, &self.worker_words);
            const stage = self.stage.load(.seq_cst);
            if (stage > 0) view.stage = @fromBackingInt(@intCast(stage - 1));
            if (self.seq.load(.seq_cst) != before) continue;
            return if (busy) view else null;
        }
        return null;
    }
};

fn storeWords(words: []std.atomic.Value(u64), text: []const u8) usize {
    const len = @min(text.len, words.len * 8);
    for (words, 0..) |*word, i| {
        var bytes: [8]u8 = @splat(0);
        const from = @min(i * 8, len);
        const to = @min(from + 8, len);
        @memcpy(bytes[0 .. to - from], text[from..to]);
        word.store(std.mem.readInt(u64, &bytes, .little), .seq_cst);
    }
    return len;
}

fn loadWords(buf: []u8, words: []const std.atomic.Value(u64)) void {
    for (words, 0..) |*word, i| std.mem.writeInt(u64, buf[i * 8 ..][0..8], word.load(.seq_cst), .little);
}

pub const Tree = struct {
    command: []const u8,
    phase: std.atomic.Value(Phase) = .init(.none),
    phase_done: std.atomic.Value(usize) = .init(0),
    phase_total: std.atomic.Value(usize) = .init(0),
    total: std.atomic.Value(usize) = .init(0),
    completed: std.atomic.Value(usize) = .init(0),
    cached: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(usize) = .init(0),
    flaky: std.atomic.Value(usize) = .init(0),
    slots: [max_slots]Slot = @splat(.{}),
    stages: [stage_count]std.atomic.Value(usize) = @splat(.init(0)),
    slot_stages: [max_counted_slots]std.atomic.Value(u8) = @splat(.init(0)),
    display: Display = .{},

    pub fn setPhase(self: *Tree, phase: Phase, total: usize) void {
        self.phase_done.store(0, .monotonic);
        self.phase_total.store(total, .monotonic);
        self.phase.store(phase, .release);
    }

    pub fn phaseStep(self: *Tree) void {
        _ = self.phase_done.fetchAdd(1, .monotonic);
    }

    pub fn childPipe(self: *Tree, slot: usize) ?ChildPipe {
        if (slot >= max_slots) return null;
        const s = &self.slots[slot];
        return .{ .cell = &s.pipe, .run = s.run.load(.acquire) };
    }

    pub fn listener(self: *Tree) events.Listener {
        return .{ .ptr = self, .onActionFn = onAction };
    }

    fn onAction(ptr: *anyopaque, event: events.ActionEvent) void {
        const self: *Tree = @ptrCast(@alignCast(ptr));
        switch (event) {
            .begin => |b| {
                inline for (.{ &self.completed, &self.cached, &self.failed, &self.flaky }) |c| c.store(0, .monotonic);
                for (&self.stages) |*c| c.store(0, .monotonic);
                for (&self.slot_stages) |*c| c.store(0, .monotonic);
                self.total.store(b.total, .monotonic);
            },
            .started => |s| {
                self.moveStage(s.slot, 0);
                if (s.slot < max_slots) self.slots[s.slot].start(s.label);
            },
            .retrying => |r| {
                self.moveStage(r.slot, 0);
                if (r.slot < max_slots) self.slots[r.slot].retry(r.attempt, r.attempts);
            },
            .stage => |st| {
                self.moveStage(st.slot, @as(u8, @backingInt(st.stage)) + 1);
                if (st.slot < max_slots) self.slots[st.slot].setStage(st.stage, st.worker);
            },
            .finished => |f| {
                if (f.slot) |slot| {
                    self.moveStage(slot, 0);
                    if (slot < max_slots) self.slots[slot].finish();
                }
                _ = self.completed.fetchAdd(1, .monotonic);
                switch (f.outcome) {
                    .cached => _ = self.cached.fetchAdd(1, .monotonic),
                    .failed, .timed_out => _ = self.failed.fetchAdd(1, .monotonic),
                    .succeeded => if (f.attempt > 1) {
                        _ = self.flaky.fetchAdd(1, .monotonic);
                    },
                    .skipped, .incompatible => {},
                }
            },
        }
    }

    fn moveStage(self: *Tree, slot: usize, to: u8) void {
        if (slot >= max_counted_slots) return;
        const from = self.slot_stages[slot].swap(to, .monotonic);
        if (from == to) return;
        if (from > 0) _ = self.stages[from - 1].fetchSub(1, .monotonic);
        if (to > 0) _ = self.stages[to - 1].fetchAdd(1, .monotonic);
    }

    pub fn snapshot(self: *const Tree) Snapshot {
        var snap: Snapshot = .{
            .phase = self.phase.load(.acquire),
            .phase_done = self.phase_done.load(.monotonic),
            .phase_total = self.phase_total.load(.monotonic),
            .counts = .{
                .total = self.total.load(.monotonic),
                .completed = self.completed.load(.monotonic),
                .cached = self.cached.load(.monotonic),
                .failed = self.failed.load(.monotonic),
                .flaky = self.flaky.load(.monotonic),
            },
            .stages = undefined,
            .slots = undefined,
        };
        for (&snap.stages, &self.stages) |*n, *c| n.* = c.load(.monotonic);
        snap.counts.queued = snap.stages[@backingInt(Stage.queued)];
        snap.counts.executing = snap.stages[@backingInt(Stage.executing)];
        for (&snap.slots, &self.slots) |*view, *slot| view.* = slot.read();
        return snap;
    }

    pub fn start(self: *Tree, io: Io) bool {
        var buf: [max_label]u8 = undefined;
        const root = std.Progress.start(io, .{
            .root_name = rootName(&buf, self.command, .{}),
            .refresh_rate_ns = tick,
        });
        if (root.index == .none) return false;
        self.display = .{ .io = io, .root = root };
        process_group.clear_progress_on_interrupt.store(true, .monotonic);
        self.display.ticker = io.concurrent(tickLoop, .{self}) catch {
            root.end();
            self.display.root = .none;
            process_group.clear_progress_on_interrupt.store(false, .monotonic);
            return false;
        };
        return true;
    }

    pub fn stop(self: *Tree) void {
        const d = &self.display;
        if (d.ticker) |*f| {
            f.cancel(d.io) catch {};
            d.ticker = null;
        }
        if (d.root.index == .none) return;
        d.endLines();
        d.endGroups();
        d.phase_node.end();
        d.phase_node = .none;
        d.root.end();
        d.root = .none;
        process_group.clear_progress_on_interrupt.store(false, .monotonic);
    }

    fn tickLoop(self: *Tree) Io.Cancelable!void {
        while (true) {
            self.refresh();
            try self.display.io.sleep(tick, .awake);
        }
    }

    fn refresh(self: *Tree) void {
        const d = &self.display;
        const snap = self.snapshot();
        const now = Io.Timestamp.now(d.io, .awake).nanoseconds;
        var buf: [max_label]u8 = undefined;
        if (snap.phase != d.phase) {
            d.endLines();
            d.endGroups();
            d.phase_node.end();
            d.phase_node = if (snap.phase == .none) .none else d.root.start(@tagName(snap.phase), 0);
            d.phase = snap.phase;
        }
        var executing_lines: usize = 0;
        for (&d.lines, &snap.slots) |*line, *maybe| {
            const place: ?Placement = if (maybe.*) |*view| placement(view) else null;
            if (place == .executing) executing_lines += 1;
            if (line.node.index == .none) continue;
            const view = if (maybe.*) |*v| v else null;
            if (view == null or view.?.run != line.run or place != line.placement) {
                line.end();
            }
        }
        var group_counts: [stage_count]usize = snap.stages;
        const executing = @backingInt(Stage.executing);
        group_counts[executing] = @max(group_counts[executing], executing_lines);
        for (&d.groups, group_counts, 0..) |*group, n, i| {
            if (n == 0) {
                group.end();
                group.* = .none;
            } else if (group.index == .none) {
                group.* = d.phase_node.start(stageName(@fromBackingInt(@intCast(i))), 0);
            }
        }
        for (&d.lines, &snap.slots, 0..) |*line, *maybe, i| {
            const view = if (maybe.*) |*v| v else continue;
            const place = placement(view);
            if (place == .hidden) continue;
            if (line.node.index == .none) {
                const parent = if (place == .executing) d.groups[executing] else d.phase_node;
                line.* = .{ .run = view.run, .placement = place, .node = parent.start(view.label(), 0), .since = now };
            }
            line.node.setName(actionName(&buf, view.label(), view.attempt, view.attempts, now - line.since, view.worker()));
            if (line.child == null and line.node.index != .none) if (ChildPipe.take(&self.slots[i].pipe, line.run)) |fd| {
                line.child = fd;
                line.in_len = 0;
            };
            if (line.child != null or line.relay != null) d.relay(line, &relay_buffers[i], now);
        }
        for (d.groups, group_counts) |group, n| group.setCompletedItems(n);
        d.phase_node.setEstimatedTotalItems(snap.phase_total);
        d.phase_node.setCompletedItems(snap.phase_done);
        d.root.setName(rootName(&buf, self.command, snap.counts));
        d.root.setEstimatedTotalItems(snap.counts.total);
        d.root.setCompletedItems(snap.counts.completed);
    }
};

const Display = struct {
    io: Io = undefined,
    root: Node = .none,
    phase: Phase = .none,
    phase_node: Node = .none,
    lines: [max_slots]Line = @splat(.{}),
    groups: [stage_count]Node = @splat(.none),
    ticker: ?Io.Future(Io.Cancelable!void) = null,

    const Line = struct {
        run: u32 = 0,
        placement: Placement = .direct,
        node: Node = .none,
        since: i96 = 0,
        child: ?ChildPipe.Fd = null,
        relay: ?ChildPipe.Fd = null,
        in_len: usize = 0,
        out_len: usize = 0,
        out_written: usize = 0,
        heard: i96 = 0,

        fn end(line: *Line) void {
            line.node.end();
            if (line.child) |fd| closeFd(fd);
            if (line.relay) |fd| closeFd(fd);
            line.* = .{};
        }
    };

    fn endLines(self: *Display) void {
        for (&self.lines) |*line| line.end();
    }

    fn endGroups(self: *Display) void {
        for (&self.groups) |*group| {
            group.end();
            group.* = .none;
        }
    }

    fn relay(self: *Display, line: *Line, bufs: *RelayBuffers, now: i96) void {
        if (line.child) |fd| {
            const rc = posix.system.read(fd, bufs.in[line.in_len..].ptr, bufs.in.len - line.in_len);
            switch (posix.errno(rc)) {
                .SUCCESS => if (rc == 0) {
                    closeFd(fd);
                    line.child = null;
                } else {
                    line.in_len += @intCast(rc);
                },
                .AGAIN, .INTR => {},
                else => {
                    closeFd(fd);
                    line.child = null;
                },
            }
            const found = lastPacket(bufs.in[0..line.in_len]);
            if (found.packet) |packet| if (line.out_written == line.out_len) {
                @memcpy(bufs.out[0..packet.len], packet);
                @memset(bufs.out[1 + @offsetOf(WireStorage, "name") ..][0..Node.max_name_len], 0);
                line.out_len = packet.len;
                line.out_written = 0;
                line.heard = now;
            };
            std.mem.copyForwards(u8, bufs.in[0 .. line.in_len - found.consumed], bufs.in[found.consumed..line.in_len]);
            line.in_len -= found.consumed;
        }
        if (line.out_len == 0) return;
        if (line.relay == null) {
            const fds = openPipe() orelse return;
            line.node.setIpcFile(self.io.userdata, .{ .handle = fds[0], .flags = .{ .nonblocking = true } });
            line.relay = fds[1];
        }
        if (line.out_written == line.out_len) {
            if (now - line.heard > quiet_after.nanoseconds) {
                @memset(bufs.out[0..root_only_len], 0);
                bufs.out[0] = 1;
                bufs.out[root_only_len - 1] = @backingInt(std.Progress.Node.OptionalIndex.none);
                line.out_len = root_only_len;
            }
            line.out_written = 0;
        }
        const rc = posix.system.write(line.relay.?, bufs.out[line.out_written..line.out_len].ptr, line.out_len - line.out_written);
        if (posix.errno(rc) == .SUCCESS) line.out_written += @intCast(rc);
    }
};

const quiet_after: Io.Duration = .fromMilliseconds(500);
const root_only_len = 1 + @sizeOf(WireStorage) + 1;

const RelayBuffers = struct {
    in: [std.Progress.max_packet_len]u8,
    out: [std.Progress.max_packet_len]u8,
};
var relay_buffers: [max_slots]RelayBuffers = undefined;

const WireStorage = extern struct {
    completed_count: u32,
    estimated_total_count: u32,
    name: [Node.max_name_len]u8 align(@alignOf(usize)),
};

comptime {
    std.debug.assert(std.Progress.max_packet_len ==
        std.math.ceilPowerOfTwoAssert(usize, 1 + 127 * (@sizeOf(WireStorage) + 1)));
}

fn lastPacket(bytes: []const u8) struct { packet: ?[]const u8, consumed: usize } {
    var at: usize = 0;
    var last: ?[]const u8 = null;
    while (at < bytes.len) {
        const n: usize = bytes[at];
        if (n == 0 or n > 127) return .{ .packet = last, .consumed = bytes.len };
        const len = 1 + n * (@sizeOf(WireStorage) + 1);
        if (at + len > bytes.len) break;
        last = bytes[at..][0..len];
        at += len;
    }
    if (last == null and bytes.len == std.Progress.max_packet_len) return .{ .packet = null, .consumed = bytes.len };
    return .{ .packet = last, .consumed = at };
}

const posix = std.posix;
const can_pipe = builtin.os.tag != .windows and builtin.os.tag != .wasi;

pub fn openPipe() ?[2]ChildPipe.Fd {
    if (!can_pipe) return null;
    const fds = Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true }) catch return null;
    if (builtin.os.tag == .linux) _ = posix.system.fcntl(fds[0], posix.F.SETPIPE_SZ, @as(u32, std.Progress.max_packet_len * 2));
    return fds;
}

pub fn closeFd(fd: ChildPipe.Fd) void {
    if (can_pipe) _ = posix.system.close(fd);
}

pub const ChildPipe = struct {
    cell: *std.atomic.Value(u64),
    run: u32,

    const empty = std.math.maxInt(u64);
    pub const Fd = std.posix.fd_t;

    fn pack(run: u32, fd: Fd) u64 {
        return @as(u64, run) << 32 | @as(u32, @bitCast(fd));
    }

    pub fn offer(self: ChildPipe, fd: Fd) void {
        self.cell.store(pack(self.run, fd), .release);
    }

    pub fn reclaim(self: ChildPipe, fd: Fd) bool {
        return self.cell.cmpxchgStrong(pack(self.run, fd), empty, .acq_rel, .acquire) == null;
    }

    pub fn take(cell: *std.atomic.Value(u64), run: u32) ?Fd {
        const v = cell.load(.acquire);
        if (v == empty or @as(u32, @truncate(v >> 32)) != run) return null;
        if (cell.cmpxchgStrong(v, empty, .acq_rel, .acquire) != null) return null;
        return @bitCast(@as(u32, @truncate(v)));
    }
};

pub fn rootName(buf: []u8, command: []const u8, counts: Counts) []const u8 {
    var w: Io.Writer = .fixed(buf);
    w.print("sindri {s}", .{command}) catch return w.buffered();
    var sep: []const u8 = ": ";
    const parts = [_]struct { n: usize, what: []const u8 }{
        .{ .n = counts.queued, .what = "queued" },
        .{ .n = counts.executing, .what = "executing remotely" },
        .{ .n = counts.cached, .what = "cached" },
        .{ .n = counts.flaky, .what = "flaky" },
        .{ .n = counts.failed, .what = "failed" },
    };
    for (parts) |p| {
        if (p.n == 0) continue;
        w.print("{s}{d} {s}", .{ sep, p.n, p.what }) catch break;
        sep = ", ";
    }
    return w.buffered();
}

pub fn actionName(buf: []u8, label: []const u8, attempt: u32, attempts: u32, elapsed_ns: i96, worker: []const u8) []const u8 {
    const worker_room = if (worker.len > 0) worker.len + 3 else 0;
    var w: Io.Writer = .fixed(buf);
    w.writeAll(label[0..@min(label.len, buf.len -| (suffix_room + worker_room))]) catch return w.buffered();
    if (attempt > 1) w.print(" attempt {d}/{d}", .{ attempt, attempts }) catch return w.buffered();
    const s: u64 = @intCast(@max(@divTrunc(elapsed_ns, std.time.ns_per_s), 0));
    if (s == 0) {} else if (s < 60) {
        w.print(" {d}s", .{s}) catch return w.buffered();
    } else if (s < 3600) {
        w.print(" {d}m{d:0>2}s", .{ s / 60, s % 60 }) catch return w.buffered();
    } else {
        w.print(" {d}h{d:0>2}m", .{ s / 3600, s % 3600 / 60 }) catch return w.buffered();
    }
    if (worker.len > 0) w.print(" ({s})", .{worker}) catch {};
    return w.buffered();
}

pub const LockedWriter = struct {
    io: Io,
    file_writer: Io.File.Writer,
    interface: Io.Writer,

    pub fn init(io: Io, file: Io.File, buffer: []u8) LockedWriter {
        return .{
            .io = io,
            .file_writer = .initStreaming(file, io, &.{}),
            .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer },
        };
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *LockedWriter = @alignCast(@fieldParentPtr("interface", w));
        _ = self.io.lockStderr(&.{}, null) catch return error.WriteFailed;
        defer self.io.unlockStderr();
        const n = try self.file_writer.interface.writeSplatHeader(w.buffered(), data, splat);
        if (w.buffer.len == 0) return n;
        return w.consume(n);
    }
};

const testing = std.testing;

test "an unbuffered LockedWriter shared by many threads keeps every block whole" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "out", .{ .read = true });
    defer file.close(io);
    var shared: LockedWriter = .init(io, file, &.{});

    const threads = 6;
    const blocks = 150;
    const pad = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";
    const W = struct {
        fn run(w: *Io.Writer, id: usize) void {
            var buf: [2048]u8 = undefined;
            for (0..blocks) |b| {
                var block: Io.Writer = .fixed(&buf);
                for (0..20) |l| block.print("t{d} b{d:0>3} l{d:0>2} " ++ pad ++ "\n", .{ id, b, l }) catch unreachable;
                w.writeAll(block.buffered()) catch {};
                w.flush() catch {};
            }
        }
    };
    var handles: [threads]std.Thread = undefined;
    for (&handles, 0..) |*h, i| h.* = try std.Thread.spawn(.{}, W.run, .{ &shared.interface, i });
    for (handles) |h| h.join();

    const text = try tmp.dir.readFileAlloc(io, "out", gpa, .unlimited);
    defer gpa.free(text);
    var next: [threads]usize = @splat(0);
    var current: usize = 0;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (lines.next()) |line| {
        try testing.expectEqual(@as(usize, 12 + pad.len), line.len);
        try testing.expect(std.mem.endsWith(u8, line, " " ++ pad));
        const id = line[1] - '0';
        if (next[current] % 20 != 0) try testing.expectEqual(current, id);
        current = id;
        const seq = next[id];
        var want: [12]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "t{d} b{d:0>3} l{d:0>2}", .{ id, seq / 20, seq % 20 }), line[0..11]);
        next[id] += 1;
    }
    for (next) |n| try testing.expectEqual(@as(usize, blocks * 20), n);
}

test "the tree is off with the flag, under --ci, or with SINDRI_NO_PROGRESS set" {
    try testing.expect(wanted(false, false, null));
    try testing.expect(wanted(false, false, ""));
    try testing.expect(wanted(false, false, "0"));
    try testing.expect(!wanted(false, false, "1"));
    try testing.expect(!wanted(true, false, null));
    try testing.expect(!wanted(false, true, null));
}

test "rootName shows only the non-zero counts" {
    var buf: [max_label]u8 = undefined;
    try testing.expectEqualStrings("sindri build", rootName(&buf, "build", .{ .total = 10, .completed = 3 }));
    try testing.expectEqualStrings("sindri test: 38 cached", rootName(&buf, "test", .{ .cached = 38 }));
    try testing.expectEqualStrings(
        "sindri build: 38 cached, 2 flaky, 1 failed",
        rootName(&buf, "build", .{ .cached = 38, .flaky = 2, .failed = 1 }),
    );
}

test "actionName adds the retry and the elapsed time from one second on" {
    var buf: [max_label]u8 = undefined;
    const s = std.time.ns_per_s;
    try testing.expectEqualStrings("//a:b#0", actionName(&buf, "//a:b#0", 1, 1, s / 2, ""));
    try testing.expectEqualStrings("//a:b#0 12s", actionName(&buf, "//a:b#0", 1, 3, 12 * s + s / 2, ""));
    try testing.expectEqualStrings("//a:b#0 attempt 2/3 1m05s", actionName(&buf, "//a:b#0", 2, 3, 65 * s, ""));
    try testing.expectEqualStrings("//a:b#0 2h03m", actionName(&buf, "//a:b#0", 1, 1, (2 * 3600 + 3 * 60 + 9) * s, ""));
}

test "actionName cuts a long label short and keeps the retry and the elapsed time" {
    var buf: [max_label]u8 = undefined;
    const long: [200]u8 = @splat('x');
    const name = actionName(&buf, &long, 100, 100, (99 * 3600 + 59 * 60) * std.time.ns_per_s, "");
    try testing.expect(name.len <= max_label);
    try testing.expect(std.mem.endsWith(u8, name, "x attempt 100/100 99h59m"));
}

test "the tree's snapshot follows the scheduler's events" {
    var tree: Tree = .{ .command = "build" };
    const l = tree.listener();
    l.emit(.{ .begin = .{ .total = 5 } });
    l.emit(.{ .started = .{ .index = 0, .slot = 0, .label = "//a:a#0" } });
    l.emit(.{ .started = .{ .index = 1, .slot = 1, .label = "//b:b#0" } });
    l.emit(.{ .finished = .{ .index = 0, .slot = 0, .outcome = .cached } });
    l.emit(.{ .retrying = .{ .index = 1, .slot = 1, .attempt = 2, .attempts = 3 } });
    l.emit(.{ .started = .{ .index = 2, .slot = 0, .label = "//c:c#0" } });
    l.emit(.{ .finished = .{ .index = 3, .slot = null, .outcome = .skipped } });

    const snap = tree.snapshot();
    try testing.expectEqual(Counts{ .total = 5, .completed = 2, .cached = 1 }, snap.counts);
    try testing.expectEqualStrings("//c:c#0", snap.slots[0].?.label());
    try testing.expectEqualStrings("//b:b#0", snap.slots[1].?.label());
    try testing.expectEqual(@as(u32, 2), snap.slots[1].?.attempt);
    try testing.expect(snap.slots[2] == null);
    const first_run = snap.slots[0].?.run;

    l.emit(.{ .finished = .{ .index = 1, .slot = 1, .outcome = .succeeded, .attempt = 2 } });
    l.emit(.{ .finished = .{ .index = 2, .slot = 0, .outcome = .failed } });
    l.emit(.{ .started = .{ .index = 4, .slot = 0, .label = "//d:d#0" } });
    const later = tree.snapshot();
    try testing.expectEqual(Counts{ .total = 5, .completed = 4, .cached = 1, .failed = 1, .flaky = 1 }, later.counts);
    try testing.expect(later.slots[1] == null);
    try testing.expect(later.slots[0].?.run != first_run);
    try testing.expectEqualStrings("//d:d#0", later.slots[0].?.label());
    var buf: [max_label]u8 = undefined;
    try testing.expectEqualStrings("sindri build: 1 cached, 1 flaky, 1 failed", rootName(&buf, tree.command, later.counts));
}

test "a slot beyond the drawn lines is counted but not shown" {
    var tree: Tree = .{ .command = "build" };
    const l = tree.listener();
    l.emit(.{ .begin = .{ .total = 1 } });
    l.emit(.{ .started = .{ .index = 0, .slot = max_slots, .label = "//a:a#0" } });
    l.emit(.{ .finished = .{ .index = 0, .slot = max_slots, .outcome = .succeeded } });
    const snap = tree.snapshot();
    try testing.expectEqual(@as(usize, 1), snap.counts.completed);
    for (snap.slots) |s| try testing.expect(s == null);
}

test "rootName splits remote actions into queued and executing" {
    var buf: [max_label]u8 = undefined;
    try testing.expectEqualStrings(
        "sindri build: 340 queued, 8 executing remotely, 38 cached, 1 failed",
        rootName(&buf, "build", .{ .queued = 340, .executing = 8, .cached = 38, .failed = 1 }),
    );
    try testing.expectEqualStrings("sindri build: 2 executing remotely", rootName(&buf, "build", .{ .executing = 2 }));
}

test "actionName ends with the remote worker and cuts the label to keep it" {
    var buf: [max_label]u8 = undefined;
    const s = std.time.ns_per_s;
    try testing.expectEqualStrings("//libs/zig/curl:test#0 12s (worker-7)", actionName(&buf, "//libs/zig/curl:test#0", 1, 1, 12 * s, "worker-7"));
    try testing.expectEqualStrings("//a:b#0 (worker-7)", actionName(&buf, "//a:b#0", 1, 1, 0, "worker-7"));
    const long: [200]u8 = @splat('x');
    const worker: [max_worker]u8 = @splat('w');
    const name = actionName(&buf, &long, 100, 100, (99 * 3600 + 59 * 60) * s, &worker);
    try testing.expect(name.len <= max_label);
    try testing.expect(std.mem.endsWith(u8, name, "x attempt 100/100 99h59m (" ++ worker ++ ")"));
}

test "remote actions are grouped by stage and only executing ones get a line" {
    var tree: Tree = .{ .command = "build" };
    const l = tree.listener();
    l.emit(.{ .begin = .{ .total = 6 } });
    for (0..5) |i| l.emit(.{ .started = .{ .index = i, .slot = i, .label = "//a:a#0" } });
    l.emit(.{ .stage = .{ .index = 0, .slot = 0, .stage = .cache_check } });
    l.emit(.{ .stage = .{ .index = 1, .slot = 1, .stage = .queued } });
    l.emit(.{ .stage = .{ .index = 2, .slot = 2, .stage = .queued } });
    l.emit(.{ .stage = .{ .index = 3, .slot = 3, .stage = .queued } });
    l.emit(.{ .stage = .{ .index = 3, .slot = 3, .stage = .executing, .worker = "worker-7" } });

    var snap = tree.snapshot();
    try testing.expectEqual(@as(usize, 2), snap.counts.queued);
    try testing.expectEqual(@as(usize, 1), snap.counts.executing);
    try testing.expectEqual(@as(usize, 1), snap.stages[@backingInt(Stage.cache_check)]);
    try testing.expectEqual(Placement.hidden, placement(&snap.slots[0].?));
    try testing.expectEqual(Placement.hidden, placement(&snap.slots[1].?));
    try testing.expectEqual(Placement.executing, placement(&snap.slots[3].?));
    try testing.expectEqualStrings("worker-7", snap.slots[3].?.worker());
    try testing.expectEqual(Placement.direct, placement(&snap.slots[4].?));

    l.emit(.{ .retrying = .{ .index = 3, .slot = 3, .attempt = 2, .attempts = 2 } });
    l.emit(.{ .finished = .{ .index = 1, .slot = 1, .outcome = .succeeded } });
    l.emit(.{ .stage = .{ .index = 2, .slot = 2, .stage = .queued } });
    snap = tree.snapshot();
    try testing.expectEqual(@as(usize, 1), snap.counts.queued);
    try testing.expectEqual(@as(usize, 0), snap.counts.executing);
    try testing.expectEqual(Placement.direct, placement(&snap.slots[3].?));
    try testing.expectEqualStrings("", snap.slots[3].?.worker());

    l.emit(.{ .started = .{ .index = 5, .slot = max_slots, .label = "//b:b#0" } });
    l.emit(.{ .stage = .{ .index = 5, .slot = max_slots, .stage = .executing } });
    l.emit(.{ .stage = .{ .index = 5, .slot = max_counted_slots, .stage = .executing } });
    try testing.expectEqual(@as(usize, 1), tree.snapshot().counts.executing);
}

test "phases carry their own count" {
    var tree: Tree = .{ .command = "test" };
    tree.setPhase(.@"test", 3);
    tree.phaseStep();
    const snap = tree.snapshot();
    try testing.expectEqual(Phase.@"test", snap.phase);
    try testing.expectEqual(@as(usize, 1), snap.phase_done);
    try testing.expectEqual(@as(usize, 3), snap.phase_total);
}

test "LockedWriter writes through to its file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "out", .{ .read = true });
    defer file.close(io);
    var buf: [8]u8 = undefined;
    var lw: LockedWriter = .init(io, file, &buf);
    try lw.interface.print("From {s}:\n{s}\n", .{ "//a:b#0", "a line longer than the buffer" });
    try lw.interface.flush();
    var shared: LockedWriter = .init(io, file, &.{});
    try shared.interface.writeAll("block\n");
    var read_buf: [128]u8 = undefined;
    const n = try file.readPositionalAll(io, &read_buf, 0);
    try testing.expectEqualStrings("From //a:b#0:\na line longer than the buffer\nblock\n", read_buf[0..n]);
}

test "a child pipe goes to the ticker or back to the worker, never to both" {
    var tree: Tree = .{ .command = "build" };
    const l = tree.listener();
    l.emit(.{ .started = .{ .index = 0, .slot = 0, .label = "//a:a#0" } });
    const first = tree.childPipe(0).?;
    first.offer(7);
    try testing.expectEqual(@as(?ChildPipe.Fd, null), ChildPipe.take(&tree.slots[0].pipe, first.run +% 1));
    try testing.expectEqual(@as(?ChildPipe.Fd, 7), ChildPipe.take(&tree.slots[0].pipe, first.run));
    try testing.expect(!first.reclaim(7));

    l.emit(.{ .finished = .{ .index = 0, .slot = 0, .outcome = .succeeded } });
    l.emit(.{ .started = .{ .index = 1, .slot = 0, .label = "//b:b#0" } });
    const second = tree.childPipe(0).?;
    try testing.expect(second.run != first.run);
    second.offer(8);
    try testing.expectEqual(@as(?ChildPipe.Fd, null), ChildPipe.take(&tree.slots[0].pipe, first.run));
    try testing.expect(second.reclaim(8));
    try testing.expectEqual(@as(?ChildPipe.Fd, null), ChildPipe.take(&tree.slots[0].pipe, second.run));

    try testing.expect(tree.childPipe(max_slots) == null);
}

test "lastPacket keeps the newest complete packet and drops a stream that lost its framing" {
    const node_len = @sizeOf(WireStorage) + 1;
    var bytes: [1 + 2 * node_len + 1 + 1 * node_len + 5]u8 = @splat(0);
    bytes[0] = 2;
    bytes[1 + 2 * node_len] = 1;
    bytes[2 + 3 * node_len] = 3;
    const full = 1 + 2 * node_len + 1 + node_len;

    const found = lastPacket(&bytes);
    try testing.expectEqual(@as(usize, full), found.consumed);
    try testing.expectEqual(@as(usize, 1 + node_len), found.packet.?.len);
    try testing.expectEqual(@as(u8, 1), found.packet.?[0]);

    const partial = lastPacket(bytes[0..node_len]);
    try testing.expect(partial.packet == null);
    try testing.expectEqual(@as(usize, 0), partial.consumed);

    var garbage: [8]u8 = @splat(200);
    const lost = lastPacket(&garbage);
    try testing.expect(lost.packet == null);
    try testing.expectEqual(@as(usize, garbage.len), lost.consumed);
}

test "the relay forwards the child's latest packet without its root name, then a root-only one once it is quiet" {
    if (!can_pipe) return error.SkipZigTest;
    const node_len = @sizeOf(WireStorage) + 1;
    const child = openPipe().?;
    defer closeFd(child[1]);
    const relay_pipe = openPipe().?;
    defer closeFd(relay_pipe[0]);

    var packets: [2 * (1 + 2 * node_len)]u8 = @splat(0);
    for (0..2) |p| {
        const packet = packets[p * (1 + 2 * node_len) ..][0 .. 1 + 2 * node_len];
        packet[0] = 2;
        @memcpy(packet[1 + @offsetOf(WireStorage, "name") ..][0..4], "root");
        packet[1 + @sizeOf(WireStorage)] = @intCast(p + 1);
        packet[1 + 2 * @sizeOf(WireStorage)] = 0xff;
    }
    try testing.expectEqual(@as(isize, packets.len), @as(isize, @intCast(posix.system.write(child[1], &packets, packets.len))));

    var display: Display = .{};
    var line: Display.Line = .{ .child = child[0], .relay = relay_pipe[1] };
    defer line.end();
    var bufs: RelayBuffers = undefined;
    display.relay(&line, &bufs, 0);

    var out: [std.Progress.max_packet_len]u8 = undefined;
    var n = posix.system.read(relay_pipe[0], &out, out.len);
    try testing.expectEqual(@as(isize, 1 + 2 * node_len), @as(isize, @intCast(n)));
    try testing.expectEqual(@as(u8, 2), out[1 + @sizeOf(WireStorage)]);
    try testing.expectEqual(@as(u8, 0), out[1 + @offsetOf(WireStorage, "name")]);

    display.relay(&line, &bufs, quiet_after.nanoseconds + 1);
    n = posix.system.read(relay_pipe[0], &out, out.len);
    try testing.expectEqual(@as(isize, root_only_len), @as(isize, @intCast(n)));
    try testing.expectEqual(@as(u8, 1), out[0]);
}

fn packetGrafts(bytes: []const u8, child_name: []const u8) bool {
    var i: usize = 0;
    while (i < bytes.len) {
        const n: usize = bytes[i];
        const storage_len = n * @sizeOf(WireStorage);
        if (i + 1 + storage_len + n > bytes.len) return false;
        const storage = bytes[i + 1 ..][0..storage_len];
        const parents = bytes[i + 1 + storage_len ..][0..n];
        i += 1 + storage_len + n;
        const name_at = @offsetOf(WireStorage, "name");
        if (n == 0 or storage[name_at] != 0) continue;
        for (1..n) |k| {
            const raw = storage[k * @sizeOf(WireStorage) + name_at ..][0..Node.max_name_len];
            const name = raw[0 .. std.mem.findScalar(u8, raw, 0) orelse raw.len];
            if (parents[k] == 0 and std.mem.eql(u8, name, child_name)) return true;
        }
    }
    return false;
}

test "a zig child's progress packets graft under the action's line" {
    if (!std.Progress.have_ipc or builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "slow.zig", .data =
        \\comptime {
        \\    @setEvalBranchQuota(2_000_000_000);
        \\    var i: u32 = 0;
        \\    while (i < 500_000_000) : (i += 1) {}
        \\}
        \\
    });
    const cache = try std.fmt.allocPrint(gpa, "{s}/cache", .{dir});
    defer gpa.free(cache);

    var env = try testing.environ.createMap(gpa);
    defer env.deinit();
    try env.put("ZIG_GLOBAL_CACHE_DIR", cache);
    try env.put("ZIG_LOCAL_CACHE_DIR", cache);

    const fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    var read_end: Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    defer read_end.close(io);
    var assign_buf: [32]u8 = undefined;
    const assign = try std.fmt.bufPrint(&assign_buf, "ZIG_PROGRESS={d}", .{fds[1]});
    var child = std.process.spawn(io, .{
        .argv = &.{ "/usr/bin/env", assign, "zig", "build-obj", "-fno-emit-bin", "slow.zig" },
        .cwd = .{ .path = dir },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .inherit_files = &.{.{ .handle = fds[1], .flags = .{ .nonblocking = false } }},
    }) catch |err| {
        _ = std.posix.system.close(fds[1]);
        return err;
    };
    _ = std.posix.system.close(fds[1]);
    defer child.kill(io);

    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(gpa);
    var buf: [std.Progress.max_packet_len]u8 = undefined;
    while (!packetGrafts(seen.items, "Semantic Analysis")) {
        const n = try read_end.readStreaming(io, &.{&buf});
        if (n == 0) return error.NoGraftedProgress;
        try seen.appendSlice(gpa, buf[0..n]);
    }
}
