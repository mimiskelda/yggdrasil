const std = @import("std");

pub const declaration = "protocol_version";

pub const source_path = "platform/Rule.roc";

pub const Range = struct {
    min: u32,
    max: u32,

    pub fn contains(self: Range, version: u32) bool {
        return version >= self.min and version <= self.max;
    }

    pub fn format(self: Range, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.min == self.max) return w.print("{d}", .{self.min});
        try w.print("{d} to {d}", .{ self.min, self.max });
    }
};

pub const supported: Range = .{ .min = 2, .max = 3 };

pub const ParseError = error{
    MissingDeclaration,
    InvalidDeclaration,
};

pub fn parse(source: []const u8) ParseError!u32 {
    var found: ?u32 = null;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, declaration)) continue;
        if (line.len > declaration.len and isIdentChar(line[declaration.len])) continue;
        const rest = std.mem.trimStart(u8, line[declaration.len..], " \t");
        if (rest.len == 0 or rest[0] != '=') continue;
        const value = std.mem.trim(u8, rest[1..], " \t");
        if (found != null) return error.InvalidDeclaration;
        if (value.len == 0 or !std.ascii.isDigit(value[0])) return error.InvalidDeclaration;
        found = std.fmt.parseInt(u32, value, 10) catch return error.InvalidDeclaration;
    }
    return found orelse error.MissingDeclaration;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

test "parse reads the one assignment and skips the annotation, comments and longer names" {
    try std.testing.expectEqual(@as(u32, 2), try parse("## The rule protocol: protocol_version = 9 in prose\n" ++
        "Rule :: [].{\n" ++
        "\tprotocol_version : U32\n" ++
        "\tprotocol_version = 2\n" ++
        "\tprotocol_version_note = 5\n" ++
        "}\n"));
    try std.testing.expectEqual(@as(u32, 3), try parse("protocol_version=3\r\n"));
}

test "parse rejects a missing, repeated or non-integer declaration" {
    try std.testing.expectError(error.MissingDeclaration, parse("Rule :: [].{\n\tprotocol_version : U32\n}\n"));
    try std.testing.expectError(error.MissingDeclaration, parse(""));
    for ([_][]const u8{
        "protocol_version = 2\nprotocol_version = 2\n",
        "protocol_version = two\n",
        "protocol_version = 2.0\n",
        "protocol_version = -2\n",
        "protocol_version = 2 # v2\n",
        "protocol_version =\n",
        "protocol_version = 99999999999\n",
    }) |source| try std.testing.expectError(error.InvalidDeclaration, parse(source));
}

test "Range prints one version or a span and knows its members" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("2", try std.fmt.bufPrint(&buf, "{f}", .{Range{ .min = 2, .max = 2 }}));
    try std.testing.expectEqualStrings("2 to 4", try std.fmt.bufPrint(&buf, "{f}", .{Range{ .min = 2, .max = 4 }}));
    try std.testing.expect((Range{ .min = 2, .max = 4 }).contains(3));
    try std.testing.expect(!(Range{ .min = 2, .max = 4 }).contains(1));
    try std.testing.expect(!(Range{ .min = 2, .max = 4 }).contains(5));
}
