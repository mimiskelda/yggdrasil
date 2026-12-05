const std = @import("std");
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

test "Diagnostic.set can wrap its own previous message" {
    var d = Diagnostic.init(std.testing.allocator);
    defer d.deinit();
    try std.testing.expect(d.get() == null);
    d.set("inner {d}", .{42});
    d.set("outer: {s}", .{d.get().?});
    try std.testing.expectEqualStrings("outer: inner 42", d.get().?);
}
