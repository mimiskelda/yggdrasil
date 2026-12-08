const std = @import("std");
const Digest = @import("../cas/digest.zig").Digest;

pub const Outcome = enum { succeeded, cached, failed, timed_out, skipped, incompatible };

pub const Stage = enum(u8) { cache_check, uploading, queued, executing };

pub const Where = enum { local, remote };

pub const Finished = struct {
    slot: ?usize,
    outcome: Outcome,
    attempt: u32 = 1,
    label: []const u8 = "",
    duration_ns: u64 = 0,
    cache: ?Where = null,
    executed: ?Where = null,
    exit_code: ?i32 = null,
    signal: ?u32 = null,
    stdout: ?Digest = null,
    stderr: ?Digest = null,
    log: ?[]const u8 = null,
};

pub const ActionEvent = union(enum) {
    begin: struct { total: usize },
    started: struct { slot: usize, label: []const u8 },
    retrying: struct { slot: usize, attempt: u32, attempts: u32, label: []const u8 = "", log: ?[]const u8 = null },
    finished: Finished,
    stage: struct { slot: usize, stage: Stage, worker: []const u8 = "" },
};

pub const Listener = struct {
    ptr: *anyopaque,
    onActionFn: *const fn (ptr: *anyopaque, event: ActionEvent) void,

    pub fn emit(self: Listener, event: ActionEvent) void {
        self.onActionFn(self.ptr, event);
    }
};

pub const Fanout = struct {
    a: Listener,
    b: Listener,

    pub fn listener(self: *Fanout) Listener {
        return .{ .ptr = self, .onActionFn = onAction };
    }

    fn onAction(ptr: *anyopaque, event: ActionEvent) void {
        const self: *Fanout = @ptrCast(@alignCast(ptr));
        self.a.emit(event);
        self.b.emit(event);
    }
};

pub fn combine(fanout: *Fanout, a: ?Listener, b: ?Listener) ?Listener {
    const first = a orelse return b;
    const second = b orelse return first;
    fanout.* = .{ .a = first, .b = second };
    return fanout.listener();
}

pub const StageReporter = struct {
    listener: Listener,
    slot: usize,

    pub fn report(self: StageReporter, stage: Stage, worker: []const u8) void {
        self.listener.emit(.{ .stage = .{ .slot = self.slot, .stage = stage, .worker = worker } });
    }
};

pub fn emit(listener: ?Listener, event: ActionEvent) void {
    if (listener) |l| l.emit(event);
}

pub fn actionTarget(id: []const u8) []const u8 {
    const hash = std.mem.lastIndexOfScalar(u8, id, '#') orelse return id;
    return id[0..hash];
}

const Recorder = struct {
    name: u8,
    log: *std.ArrayList(u8),

    fn listener(self: *Recorder) Listener {
        return .{ .ptr = self, .onActionFn = onAction };
    }

    fn onAction(ptr: *anyopaque, event: ActionEvent) void {
        const self: *Recorder = @ptrCast(@alignCast(ptr));
        const kind: u8 = switch (event) {
            .begin => 'b',
            .started => 's',
            .finished => 'f',
            else => '?',
        };
        self.log.appendSliceAssumeCapacity(&.{ self.name, kind });
    }
};

test "combine passes events to each listener given, in order, and to none without one" {
    var buf: [64]u8 = undefined;
    var log: std.ArrayList(u8) = .initBuffer(&buf);
    var a: Recorder = .{ .name = 'a', .log = &log };
    var b: Recorder = .{ .name = 'b', .log = &log };
    var fanout: Fanout = undefined;
    try std.testing.expectEqual(null, combine(&fanout, null, null));
    emit(combine(&fanout, a.listener(), null), .{ .begin = .{ .total = 1 } });
    emit(combine(&fanout, null, b.listener()), .{ .begin = .{ .total = 1 } });
    const both = combine(&fanout, a.listener(), b.listener());
    emit(both, .{ .started = .{ .slot = 0, .label = "//a:a#0" } });
    emit(both, .{ .finished = .{ .slot = 0, .outcome = .succeeded } });
    try std.testing.expectEqualStrings("abbbasbsafbf", log.items);
}
