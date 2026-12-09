const std = @import("std");
const rule_file = @import("rule_file.zig");

pub const declaration = "protocol_version";

pub const source_path = rule_file.zig_library_dir ++ "/src/protocol.zig";

pub const declaration_line = "`pub const " ++ declaration ++ " = <integer>;`";

pub const supported: u32 = 4;

pub const ParseError = error{
    MissingDeclaration,
    InvalidDeclaration,
};

pub fn parse(source: []const u8) ParseError!u32 {
    const head = "pub const " ++ declaration;
    var found: ?u32 = null;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, head)) continue;
        if (line.len > head.len and isIdentChar(line[head.len])) continue;
        const rest = std.mem.trimStart(u8, line[head.len..], " \t");
        if (rest.len == 0 or rest[0] != '=') continue;
        if (found != null) return error.InvalidDeclaration;
        const value = std.mem.trim(u8, rest[1..], " \t");
        if (value.len < 2 or value[value.len - 1] != ';') return error.InvalidDeclaration;
        const digits = std.mem.trimEnd(u8, value[0 .. value.len - 1], " \t");
        if (digits.len == 0 or !std.ascii.isDigit(digits[0])) return error.InvalidDeclaration;
        found = std.fmt.parseInt(u32, digits, 10) catch return error.InvalidDeclaration;
    }
    return found orelse error.MissingDeclaration;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

test "parse reads the one public constant and skips other declarations" {
    try std.testing.expectEqual(@as(u32, 3), try parse("const std = @import(\"std\");\n\npub const protocol_version = 3;\n\npub const protocol_version_note = 5;\nconst protocol_version = 9;\n"));
    try std.testing.expectEqual(@as(u32, 2), try parse("pub const protocol_version=2 ;\r\n"));
    try std.testing.expectError(error.MissingDeclaration, parse("protocol_version = 2\n"));
    try std.testing.expectError(error.MissingDeclaration, parse(""));
    for ([_][]const u8{
        "pub const protocol_version = 2;\npub const protocol_version = 2;\n",
        "pub const protocol_version = 2\n",
        "pub const protocol_version = two;\n",
        "pub const protocol_version = 2.0;\n",
        "pub const protocol_version = -2;\n",
        "pub const protocol_version = 1 + 1;\n",
        "pub const protocol_version = ;\n",
        "pub const protocol_version = 99999999999;\n",
    }) |source| try std.testing.expectError(error.InvalidDeclaration, parse(source));
}
