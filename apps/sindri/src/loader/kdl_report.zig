const std = @import("std");
const Io = std.Io;
const kdl = @import("kdl");
const diagnostic = @import("../diagnostic/diagnostic.zig");
const Allocator = std.mem.Allocator;

pub fn parse(allocator: Allocator, path: []const u8, source: []const u8, diag: ?*diagnostic.Diagnostic) kdl.ParseError!kdl.Document {
    var info: kdl.ErrorInfo = .{};
    return kdl.parseReporting(allocator, source, &info) catch |err| {
        if (diag) |d| at(d, path, source, info.offset, "{s}", .{kdl.describe(err)});
        return err;
    };
}

pub fn at(d: *diagnostic.Diagnostic, path: []const u8, source: []const u8, offset: usize, comptime fmt: []const u8, args: anytype) void {
    var out: Io.Writer.Allocating = .init(d.allocator);
    defer out.deinit();
    write(&out.writer, path, source, offset, fmt, args) catch return;
    d.set("{s}", .{out.written()});
}

pub fn write(w: *Io.Writer, path: []const u8, source: []const u8, offset: usize, comptime fmt: []const u8, args: anytype) Io.Writer.Error!void {
    const loc = kdl.locate(source, offset);
    try w.print("{s}:{d}:{d}: ", .{ path, loc.line, loc.column });
    try w.print(fmt, args);
    try w.writeAll("\n    ");
    for (loc.line_text) |c| try w.writeByte(if (c == '\t' or (c >= 0x20 and c != 0x7f)) c else '?');
    try w.writeAll("\n    ");
    for (loc.line_text[0..@min(loc.line_offset, loc.line_text.len)]) |c| switch (c) {
        '\t' => try w.writeByte('\t'),
        0x80...0xBF => {},
        else => try w.writeByte(' '),
    };
    try w.writeByte('^');
}

test "parse names the file, line and column of a syntax error and points at it" {
    const gpa = std.testing.allocator;
    var d = diagnostic.Diagnostic.init(gpa);
    defer d.deinit();
    try std.testing.expectError(error.UnclosedChildrenBlock, parse(gpa, "pkg/BUILD.kdl", "a \"x\"\n\tgenrule \"b\" {\n  cmd \"true\"\n", &d));
    try std.testing.expectEqualStrings(
        "pkg/BUILD.kdl:2:14: children block `{` is never closed\n    \tgenrule \"b\" {\n    \t            ^",
        d.get().?,
    );
}

test "write places the caret under a character after multi-byte text" {
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const src = "n \"\u{e9}\u{e9}\" 12abc\n";
    try write(&out.writer, "WORKSPACE.kdl", src, std.mem.find(u8, src, "12abc").?, "invalid number", .{});
    try std.testing.expectEqualStrings(
        "WORKSPACE.kdl:1:8: invalid number\n    n \"\u{e9}\u{e9}\" 12abc\n           ^",
        out.written(),
    );
}
