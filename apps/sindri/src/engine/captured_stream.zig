const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Digest = @import("../cas/digest.zig").Digest;

pub const File = struct {
    file: Io.File,
    digest: Digest,
};

pub const Stream = union(enum) {
    bytes: []const u8,
    file: File,

    pub const empty: Stream = .{ .bytes = &.{} };

    pub fn len(s: Stream) u64 {
        return switch (s) {
            .bytes => |b| b.len,
            .file => |f| f.digest.size_bytes,
        };
    }

    pub fn deinit(s: *Stream, io: Io, gpa: Allocator) void {
        switch (s.*) {
            .bytes => |b| gpa.free(b),
            .file => |f| f.file.close(io),
        }
        s.* = empty;
    }

    pub fn take(s: *Stream) Stream {
        const out = s.*;
        s.* = empty;
        return out;
    }

    pub fn readTail(s: Stream, io: Io, buf: []u8) ![]const u8 {
        switch (s) {
            .bytes => |b| return b[b.len - @min(b.len, buf.len) ..],
            .file => |f| {
                const size = f.digest.size_bytes;
                const n: usize = @intCast(@min(size, buf.len));
                const got = try f.file.readPositionalAll(io, buf[0..n], size - n);
                if (got != n) return error.EndOfStream;
                return buf[0..n];
            },
        }
    }

    pub fn forEachChunk(s: Stream, io: Io, sink: anytype) !void {
        switch (s) {
            .bytes => |b| if (b.len > 0) try sink.write(b),
            .file => |f| {
                var buf: [chunk_size]u8 = undefined;
                var off: u64 = 0;
                while (off < f.digest.size_bytes) {
                    const want: usize = @intCast(@min(buf.len, f.digest.size_bytes - off));
                    const n = try f.file.readPositional(io, &.{buf[0..want]}, off);
                    if (n == 0) return error.EndOfStream;
                    try sink.write(buf[0..n]);
                    off += n;
                }
            },
        }
    }

    pub fn writeTo(s: Stream, io: Io, w: *Io.Writer) !void {
        try s.forEachChunk(io, WriterSink{ .w = w });
    }

    pub fn readAlloc(s: Stream, io: Io, gpa: Allocator) ![]u8 {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try s.writeTo(io, &out.writer);
        return out.toOwnedSlice();
    }
};

pub const chunk_size = 16 * 1024;

const WriterSink = struct {
    w: *Io.Writer,
    pub fn write(self: WriterSink, chunk: []const u8) Io.Writer.Error!void {
        try self.w.writeAll(chunk);
    }
};

test "Stream reads a file's tail and content in chunks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var content: [3 * chunk_size + 5]u8 = undefined;
    for (&content, 0..) |*c, i| c.* = @intCast(i % 251);
    try tmp.dir.writeFile(io, .{ .sub_path = "s", .data = &content });
    var s: Stream = .{ .file = .{ .file = try tmp.dir.openFile(io, "s", .{}), .digest = Digest.fromBytes(&content) } };
    defer s.deinit(io, gpa);

    try std.testing.expectEqual(@as(u64, content.len), s.len());
    var buf: [7]u8 = undefined;
    try std.testing.expectEqualSlices(u8, content[content.len - 7 ..], try s.readTail(io, &buf));
    const all = try s.readAlloc(io, gpa);
    defer gpa.free(all);
    try std.testing.expectEqualSlices(u8, &content, all);

    const b: Stream = .{ .bytes = "abc" };
    try std.testing.expectEqualStrings("bc", try b.readTail(io, buf[0..2]));
    try std.testing.expectEqualStrings("abc", try b.readTail(io, &buf));
}
