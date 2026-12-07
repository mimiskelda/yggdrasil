const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Diagnostic = struct {
    allocator: Allocator,
    message: ?[]u8 = null,

    pub fn init(allocator: Allocator) Diagnostic {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Diagnostic) void {
        if (self.message) |m| self.allocator.free(m);
        self.message = null;
    }

    pub fn set(self: *Diagnostic, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.allocator, fmt, args) catch return;
        if (self.message) |m| self.allocator.free(m);
        self.message = msg;
    }

    pub fn clear(self: *Diagnostic) void {
        if (self.message) |m| self.allocator.free(m);
        self.message = null;
    }

    pub fn get(self: *const Diagnostic) ?[]const u8 {
        return self.message;
    }
};

pub fn report(diag: ?*Diagnostic, comptime fmt: []const u8, args: anytype) void {
    if (diag) |d| d.set(fmt, args);
}

var include_key: [16]u8 = undefined;
var include_key_state: std.atomic.Value(u8) = .init(0);

fn includeKey(io: Io) *const [16]u8 {
    while (true) switch (include_key_state.load(.acquire)) {
        2 => return &include_key,
        0 => if (include_key_state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
            io.random(&include_key);
            include_key_state.store(2, .release);
        },
        else => std.atomic.spinLoopHint(),
    };
}

fn includeMarker(key: *const [16]u8) [2 + 2 * key.len]u8 {
    var out: [2 + 2 * key.len]u8 = undefined;
    out[0] = 0;
    out[out.len - 1] = 0;
    out[1 .. out.len - 1].* = std.fmt.bytesToHex(key.*, .lower);
    return out;
}

pub fn writeInclude(io: Io, w: *Io.Writer, path: []const u8) Io.Writer.Error!void {
    try w.writeAll(&includeMarker(includeKey(io)));
    try w.writeAll(path);
    try w.writeByte(0);
}

pub fn writeMessage(io: Io, w: *Io.Writer, message: []const u8) Io.Writer.Error!void {
    if (include_key_state.load(.acquire) != 2) return w.writeAll(message);
    const marker = includeMarker(&include_key);
    var rest = message;
    while (std.mem.indexOf(u8, rest, &marker)) |start| {
        const path_start = start + marker.len;
        const end = std.mem.indexOfScalarPos(u8, rest, path_start, 0) orelse break;
        try w.writeAll(rest[0..start]);
        const path = rest[path_start..end];
        copyFile(io, w, path) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            else => try w.print("(the report in {s} cannot be read: {s})\n", .{ path, @errorName(err) }),
        };
        rest = rest[end + 1 ..];
    }
    try w.writeAll(rest);
}

fn copyFile(io: Io, w: *Io.Writer, path: []const u8) !void {
    const file = try Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    var buf: [16 * 1024]u8 = undefined;
    var off: u64 = 0;
    while (true) {
        const n = try file.readPositional(io, &.{&buf}, off);
        if (n == 0) return;
        try w.writeAll(buf[0..n]);
        off += n;
    }
}

test "writeMessage streams an included file in place and leaves other text alone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "report.log", .data = "line 1\nline 2\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "report.log", gpa);
    defer gpa.free(path);

    var msg: Io.Writer.Allocating = .init(gpa);
    defer msg.deinit();
    try msg.writer.writeAll("before\n");
    try writeInclude(io, &msg.writer, path);
    try msg.writer.writeAll("after\x00forged\x00\n");
    try writeInclude(io, &msg.writer, "/nonexistent/sindri-report.log");

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try writeMessage(io, &out.writer, msg.written());
    try std.testing.expectEqualStrings(
        "before\nline 1\nline 2\nafter\x00forged\x00\n(the report in /nonexistent/sindri-report.log cannot be read: FileNotFound)\n",
        out.written(),
    );
}

test "Diagnostic.set can wrap its own previous message" {
    var d = Diagnostic.init(std.testing.allocator);
    defer d.deinit();
    try std.testing.expect(d.get() == null);
    d.set("inner {d}", .{42});
    d.set("outer: {s}", .{d.get().?});
    try std.testing.expectEqualStrings("outer: inner 42", d.get().?);
}
