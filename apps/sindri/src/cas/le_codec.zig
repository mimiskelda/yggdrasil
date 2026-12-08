const std = @import("std");
const Allocator = std.mem.Allocator;
const Digest = @import("digest.zig").Digest;

pub const Error = error{Truncated};

pub fn intBytes(comptime T: type, value: T) [@sizeOf(T)]u8 {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, value, .little);
    return buf;
}

pub fn appendInt(comptime T: type, list: *std.ArrayList(u8), allocator: Allocator, value: T) Allocator.Error!void {
    try list.appendSlice(allocator, &intBytes(T, value));
}

pub fn appendDigest(list: *std.ArrayList(u8), allocator: Allocator, digest: Digest) Allocator.Error!void {
    try list.appendSlice(allocator, &digest.hash);
    try appendInt(u64, list, allocator, digest.size_bytes);
}

pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn remaining(self: *const Reader) usize {
        return self.bytes.len - self.pos;
    }

    pub fn slice(self: *Reader, len: usize) Error![]const u8 {
        if (len > self.remaining()) return error.Truncated;
        const s = self.bytes[self.pos .. self.pos + len];
        self.pos += len;
        return s;
    }

    pub fn int(self: *Reader, comptime T: type) Error!T {
        const s = try self.slice(@sizeOf(T));
        return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
    }

    pub fn digest(self: *Reader) Error!Digest {
        const hash_slice = try self.slice(32);
        var hash: [32]u8 = undefined;
        @memcpy(&hash, hash_slice);
        return .{ .hash = hash, .size_bytes = try self.int(u64) };
    }
};

test "Reader decodes what the append helpers encode" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const d = Digest.fromBytes("hello");
    try appendInt(u32, &out, gpa, 0xdead_beef);
    try appendInt(i32, &out, gpa, -2);
    try appendInt(u64, &out, gpa, 0x0102_0304_0506_0708);
    try appendDigest(&out, gpa, d);
    try out.appendSlice(gpa, "xy");

    try std.testing.expectEqualSlices(u8, &.{ 0xef, 0xbe, 0xad, 0xde }, out.items[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0xfe, 0xff, 0xff, 0xff }, out.items[4..8]);
    try std.testing.expectEqualSlices(u8, &.{ 8, 7, 6, 5, 4, 3, 2, 1 }, out.items[8..16]);

    var r: Reader = .{ .bytes = out.items };
    try std.testing.expectEqual(@as(u32, 0xdead_beef), try r.int(u32));
    try std.testing.expectEqual(@as(i32, -2), try r.int(i32));
    try std.testing.expectEqual(@as(u64, 0x0102_0304_0506_0708), try r.int(u64));
    try std.testing.expect((try r.digest()).eql(d));
    try std.testing.expectEqualStrings("xy", try r.slice(2));
    try std.testing.expectEqual(@as(usize, 0), r.remaining());
}

test "Reader rejects reads past the end without moving" {
    const bytes = [_]u8{ 1, 2, 3 };
    var r: Reader = .{ .bytes = &bytes };
    try std.testing.expectError(error.Truncated, r.int(u32));
    try std.testing.expectError(error.Truncated, r.slice(std.math.maxInt(usize)));
    try std.testing.expectError(error.Truncated, r.digest());
    try std.testing.expectEqual(@as(usize, 0), r.pos);
    try std.testing.expectEqualSlices(u8, &bytes, try r.slice(3));
    try std.testing.expectError(error.Truncated, r.slice(1));
}
