const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const action_cache = @import("../cas/action_cache.zig");

pub const ActionDigest = action_cache.ActionDigest;
pub const ActionResult = action_cache.ActionResult;
pub const OutputFile = action_cache.OutputFile;
pub const Digest = action_cache.Digest;

const Held = struct {
    output_files: []const OutputFile,
    exit_code: i32,
    stdout_digest: Digest,
    stderr_digest: Digest,
};

pub const Actions = struct {
    gpa: Allocator,
    lock: Io.Mutex = .init,
    arena: std.heap.ArenaAllocator,
    produced: std.AutoHashMapUnmanaged([32]u8, ?Held) = .empty,
    executions: usize = 0,
    repeated: usize = 0,

    pub fn init(gpa: Allocator) Actions {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Actions) void {
        self.produced.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn contains(self: *Actions, io: Io, digest: ActionDigest) bool {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        return self.produced.contains(digest.hash);
    }

    pub fn heldResult(self: *Actions, io: Io, allocator: Allocator, digest: ActionDigest) Allocator.Error!?ActionResult {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const held = (self.produced.get(digest.hash) orelse return null) orelse return null;
        return try ActionResult.create(allocator, held.output_files, held.exit_code, held.stdout_digest, held.stderr_digest);
    }

    pub fn recordExecuted(self: *Actions, io: Io, digest: ActionDigest, hold: ?*const ActionResult) Allocator.Error!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        self.executions += 1;
        const gop = try self.produced.getOrPut(self.gpa, digest.hash);
        if (gop.found_existing) self.repeated += 1;
        if (!gop.found_existing or gop.value_ptr.* == null) gop.value_ptr.* = if (hold) |r| try self.keep(r) else null;
    }

    pub fn repeatedCount(self: *Actions, io: Io) usize {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        return self.repeated;
    }

    pub fn recordProduced(self: *Actions, io: Io, digest: ActionDigest, hold: ?*const ActionResult) Allocator.Error!void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const gop = try self.produced.getOrPut(self.gpa, digest.hash);
        if (!gop.found_existing or gop.value_ptr.* == null) gop.value_ptr.* = if (hold) |r| try self.keep(r) else null;
    }

    fn keep(self: *Actions, r: *const ActionResult) Allocator.Error!Held {
        const a = self.arena.allocator();
        const files = try a.alloc(OutputFile, r.output_files.len);
        for (files, r.output_files) |*dst, src| dst.* = .{ .path = try a.dupe(u8, src.path), .digest = src.digest, .is_executable = src.is_executable };
        return .{ .output_files = files, .exit_code = r.exit_code, .stdout_digest = r.stdout_digest, .stderr_digest = r.stderr_digest };
    }
};

test "an action executed again in the same invocation is counted as repeated" {
    var actions: Actions = .init(std.testing.allocator);
    defer actions.deinit();
    const io = std.testing.io;
    const a = ActionDigest.fromBytes("a");
    const b = ActionDigest.fromBytes("b");
    try std.testing.expect(!actions.contains(io, a));
    try actions.recordExecuted(io, a, null);
    try actions.recordProduced(io, b, null);
    try std.testing.expect(actions.contains(io, a) and actions.contains(io, b));
    try std.testing.expectEqual(@as(usize, 0), actions.repeated);
    try actions.recordExecuted(io, b, null);
    try actions.recordExecuted(io, a, null);
    try std.testing.expectEqual(@as(usize, 3), actions.executions);
    try std.testing.expectEqual(@as(usize, 2), actions.repeated);
}

test "a held result is handed back whole, and an action recorded without one has none" {
    const gpa = std.testing.allocator;
    var actions: Actions = .init(gpa);
    defer actions.deinit();
    const io = std.testing.io;
    const out = Digest.fromBytes("out");
    const stdout = Digest.fromBytes("stdout");
    {
        var result = try ActionResult.create(gpa, &.{.{ .path = "pkg/out.txt", .digest = out, .is_executable = true }}, 0, stdout, Digest.empty);
        defer result.deinit();
        try actions.recordExecuted(io, ActionDigest.fromBytes("remote"), &result);
    }
    try actions.recordExecuted(io, ActionDigest.fromBytes("local"), null);

    var held = (try actions.heldResult(io, gpa, ActionDigest.fromBytes("remote"))).?;
    defer held.deinit();
    try std.testing.expectEqual(@as(usize, 1), held.output_files.len);
    try std.testing.expectEqualStrings("pkg/out.txt", held.output_files[0].path);
    try std.testing.expectEqual(out, held.output_files[0].digest);
    try std.testing.expect(held.output_files[0].is_executable);
    try std.testing.expectEqual(stdout, held.stdout_digest);
    try std.testing.expect((try actions.heldResult(io, gpa, ActionDigest.fromBytes("local"))) == null);
    try std.testing.expect((try actions.heldResult(io, gpa, ActionDigest.fromBytes("unknown"))) == null);
}
