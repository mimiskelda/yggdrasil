const std = @import("std");

pub const Outcome = enum { succeeded, cached, failed, timed_out, skipped, incompatible };

pub const Stage = enum(u8) { cache_check, uploading, queued, executing };

pub const ActionEvent = union(enum) {
    begin: struct { total: usize },
    started: struct { index: usize, slot: usize, label: []const u8 },
    retrying: struct { index: usize, slot: usize, attempt: u32, attempts: u32 },
    finished: struct { index: usize, slot: ?usize, outcome: Outcome, attempt: u32 = 1 },
    stage: struct { index: usize, slot: usize, stage: Stage, worker: []const u8 = "" },
};

pub const Listener = struct {
    ptr: *anyopaque,
    onActionFn: *const fn (ptr: *anyopaque, event: ActionEvent) void,

    pub fn emit(self: Listener, event: ActionEvent) void {
        self.onActionFn(self.ptr, event);
    }
};

pub const StageReporter = struct {
    listener: Listener,
    index: usize,
    slot: usize,

    pub fn report(self: StageReporter, stage: Stage, worker: []const u8) void {
        self.listener.emit(.{ .stage = .{ .index = self.index, .slot = self.slot, .stage = stage, .worker = worker } });
    }
};

pub fn emit(listener: ?Listener, event: ActionEvent) void {
    if (listener) |l| l.emit(event);
}
