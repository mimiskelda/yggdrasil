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
