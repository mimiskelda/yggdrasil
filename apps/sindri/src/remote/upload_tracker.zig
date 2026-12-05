const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const digest_mod = @import("../cas/digest.zig");

pub const CasDigest = digest_mod.Digest;

pub const UploadTracker = struct {
    gpa: Allocator,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    present: std.AutoHashMapUnmanaged([32]u8, u64) = .empty,
    in_flight: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    sequence: u64 = 0,
    epoch: u64 = 0,
    waiters: usize = 0,

    pub fn init(gpa: Allocator) UploadTracker {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *UploadTracker) void {
        self.present.deinit(self.gpa);
        self.in_flight.deinit(self.gpa);
        self.* = undefined;
    }

    pub const Unknown = struct {
        digests: []CasDigest,
        epoch: u64,
    };

    pub fn unknown(self: *UploadTracker, io: Io, allocator: Allocator, digests: []const CasDigest) Allocator.Error!Unknown {
        var out: std.ArrayList(CasDigest) = .empty;
        errdefer out.deinit(allocator);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (digests) |d| if (!self.present.contains(d.hash)) try out.append(allocator, d);
        return .{ .digests = try out.toOwnedSlice(allocator), .epoch = self.epoch };
    }

    pub fn markPresent(self: *UploadTracker, io: Io, checked: []const CasDigest, missing: []const CasDigest, epoch: u64) Allocator.Error!void {
        var absent = std.AutoHashMapUnmanaged([32]u8, void).empty;
        defer absent.deinit(self.gpa);
        for (missing) |d| try absent.put(self.gpa, d.hash, {});
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.epoch != epoch) return;
        for (checked) |d| if (!absent.contains(d.hash)) {
            const gop = try self.present.getOrPut(self.gpa, d.hash);
            if (!gop.found_existing) gop.value_ptr.* = 0;
        };
    }

    pub const Claim = struct {
        mine: []CasDigest,
        theirs: []CasDigest,
        buf: []CasDigest,

        pub fn deinit(self: *Claim, allocator: Allocator) void {
            allocator.free(self.buf);
        }
    };

    pub fn claim(self: *UploadTracker, io: Io, allocator: Allocator, missing: []const CasDigest, force: bool) Allocator.Error!Claim {
        const buf = try allocator.alloc(CasDigest, 2 * missing.len);
        errdefer allocator.free(buf);
        var mine: usize = 0;
        var theirs: usize = 0;

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.in_flight.ensureUnusedCapacity(self.gpa, @intCast(missing.len));
        if (force) self.epoch += 1;
        for (missing) |d| {
            if (force) {
                _ = self.present.remove(d.hash);
            } else if (self.present.contains(d.hash)) continue;
            const gop = self.in_flight.getOrPutAssumeCapacity(d.hash);
            if (gop.found_existing) {
                if (!containsHash(buf[missing.len..][0..theirs], d)) {
                    buf[missing.len + theirs] = d;
                    theirs += 1;
                }
            } else {
                buf[mine] = d;
                mine += 1;
            }
        }
        return .{ .mine = buf[0..mine], .theirs = buf[missing.len..][0..theirs], .buf = buf };
    }

    pub fn release(self: *UploadTracker, io: Io, digests: []const CasDigest, uploaded: bool) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const remember = uploaded and if (self.present.ensureUnusedCapacity(self.gpa, @intCast(digests.len))) true else |_| false;
        if (uploaded and digests.len > 0) self.sequence += 1;
        for (digests) |d| {
            _ = self.in_flight.remove(d.hash);
            if (remember) self.present.putAssumeCapacity(d.hash, self.sequence);
        }
        self.cond.broadcast(io);
    }

    pub fn wait(self: *UploadTracker, io: Io, allocator: Allocator, digests: []const CasDigest) (Allocator.Error || Io.Cancelable)![]CasDigest {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        outer: while (true) {
            for (digests) |d| if (self.in_flight.contains(d.hash)) {
                self.waiters += 1;
                defer self.waiters -= 1;
                try self.cond.wait(io, &self.mutex);
                continue :outer;
            };
            break;
        }
        var failed: std.ArrayList(CasDigest) = .empty;
        errdefer failed.deinit(allocator);
        for (digests) |d| if (!self.present.contains(d.hash)) try failed.append(allocator, d);
        return failed.toOwnedSlice(allocator);
    }

    pub fn waiting(self: *UploadTracker, io: Io) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.waiters;
    }

    pub fn lastUpload(self: *UploadTracker, io: Io) u64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.sequence;
    }

    pub fn uploadedSince(self: *UploadTracker, io: Io, digests: []const CasDigest, since: u64) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (digests) |d| if (self.present.get(d.hash)) |seq| if (seq > since) return true;
        return false;
    }
};

fn containsHash(digests: []const CasDigest, d: CasDigest) bool {
    for (digests) |x| if (std.mem.eql(u8, &x.hash, &d.hash)) return true;
    return false;
}

test "UploadTracker hands each missing blob to one uploader and remembers what is present" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var t: UploadTracker = .init(gpa);
    defer t.deinit();
    const a = CasDigest.fromBytes("a");
    const b = CasDigest.fromBytes("b");
    const c = CasDigest.fromBytes("c");

    const first_check = try t.unknown(io, gpa, &.{ a, b, c });
    defer gpa.free(first_check.digests);
    try t.markPresent(io, first_check.digests, &.{ b, c }, first_check.epoch);
    const check = try t.unknown(io, gpa, &.{ a, b, c });
    defer gpa.free(check.digests);
    try std.testing.expectEqual(2, check.digests.len);

    var first = try t.claim(io, gpa, &.{ b, c }, false);
    defer first.deinit(gpa);
    try std.testing.expectEqual(2, first.mine.len);
    var second = try t.claim(io, gpa, &.{ b, c, c }, false);
    defer second.deinit(gpa);
    try std.testing.expectEqual(0, second.mine.len);
    try std.testing.expectEqual(2, second.theirs.len);

    const before = t.lastUpload(io);
    t.release(io, first.mine[0..1], true);
    t.release(io, first.mine[1..2], false);
    try std.testing.expect(t.uploadedSince(io, &.{b}, before));
    try std.testing.expect(!t.uploadedSince(io, &.{ a, c }, before));
    const failed = try t.wait(io, gpa, second.theirs);
    defer gpa.free(failed);
    try std.testing.expectEqual(1, failed.len);
    try std.testing.expect(failed[0].eql(c));
}

test "a forced claim takes a blob back from present, and an older answer cannot mark it again" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var t: UploadTracker = .init(gpa);
    defer t.deinit();
    const x = CasDigest.fromBytes("x");

    const stale = try t.unknown(io, gpa, &.{x});
    defer gpa.free(stale.digests);
    const fresh = try t.unknown(io, gpa, &.{x});
    defer gpa.free(fresh.digests);
    try t.markPresent(io, fresh.digests, &.{}, fresh.epoch);
    var forced = try t.claim(io, gpa, &.{x}, true);
    defer forced.deinit(gpa);
    try std.testing.expectEqual(1, forced.mine.len);
    try t.markPresent(io, stale.digests, &.{}, stale.epoch);
    const after = try t.unknown(io, gpa, &.{x});
    defer gpa.free(after.digests);
    try std.testing.expectEqual(1, after.digests.len);
    t.release(io, forced.mine, true);
}
