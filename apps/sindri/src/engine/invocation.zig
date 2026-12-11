const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const action_cache = @import("../cas/action_cache.zig");

pub const ActionDigest = action_cache.ActionDigest;

pub const Actions = struct {
    gpa: Allocator,
    lock: Io.Mutex = .init,
    produced: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    executions: usize = 0,
    repeated: usize = 0,

    pub fn init(gpa: Allocator) Actions {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Actions) void {
        self.produced.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn contains(self: *Actions, io: Io, digest: ActionDigest) bool {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        return self.produced.contains(digest.hash);
    }

    pub fn recordExecuted(self: *Actions, io: Io, digest: ActionDigest) Allocator.Error!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        self.executions += 1;
        const gop = try self.produced.getOrPut(self.gpa, digest.hash);
        if (gop.found_existing) self.repeated += 1;
    }

    pub fn repeatedCount(self: *Actions, io: Io) usize {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        return self.repeated;
    }

    pub fn recordProduced(self: *Actions, io: Io, digest: ActionDigest) Allocator.Error!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        try self.produced.put(self.gpa, digest.hash, {});
    }
};

test "an action executed again in the same invocation is counted as repeated" {
    var actions: Actions = .init(std.testing.allocator);
    defer actions.deinit();
    const io = std.testing.io;
    const a = ActionDigest.fromBytes("a");
    const b = ActionDigest.fromBytes("b");
    try std.testing.expect(!actions.contains(io, a));
    try actions.recordExecuted(io, a);
    try actions.recordProduced(io, b);
    try std.testing.expect(actions.contains(io, a) and actions.contains(io, b));
    try std.testing.expectEqual(@as(usize, 0), actions.repeated);
    try actions.recordExecuted(io, b);
    try actions.recordExecuted(io, a);
    try std.testing.expectEqual(@as(usize, 3), actions.executions);
    try std.testing.expectEqual(@as(usize, 2), actions.repeated);
}
