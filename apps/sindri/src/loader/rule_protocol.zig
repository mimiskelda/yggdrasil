const std = @import("std");
const rule_file = @import("rule_file.zig");
const zig_decl = @import("zig_decl.zig");

pub const declaration = "protocol_version";

pub const source_path = rule_file.zig_library_dir ++ "/src/protocol.zig";

pub const declaration_line = "`pub const " ++ declaration ++ " = <integer>;`";

pub const supported: u32 = 4;

pub const ParseError = zig_decl.Error;

pub fn parse(a: std.mem.Allocator, source: []const u8) ParseError!u32 {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const tree = try zig_decl.parseTree(scratch.allocator(), source);
    return zig_decl.integer(u32, &tree, try zig_decl.publicConst(&tree, declaration));
}

test "parse reads the one public constant and skips other declarations" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(@as(u32, 3), try parse(a, "const std = @import(\"std\");\n\npub const protocol_version = 3;\n\npub const protocol_version_note = 5;\n"));
    try std.testing.expectEqual(@as(u32, 2), try parse(a, "pub const protocol_version=2 ;\r\n"));
    try std.testing.expectEqual(@as(u32, 4), try parse(a, "pub const protocol_version: u32 = 4; // the wire format\n"));
    try std.testing.expectEqual(@as(u32, 4), try parse(a, "pub const S = struct {\n    pub const protocol_version = 9;\n};\npub const protocol_version = 4;\n"));
    try std.testing.expectError(error.MissingDeclaration, parse(a, "protocol_version = 2\n"));
    try std.testing.expectError(error.MissingDeclaration, parse(a, "const protocol_version = 2;\n"));
    try std.testing.expectError(error.MissingDeclaration, parse(a, ""));
    for ([_][]const u8{
        "pub const protocol_version = 2;\npub const protocol_version = 2;\n",
        "pub const protocol_version = 2\n",
        "pub const protocol_version = two;\n",
        "pub const protocol_version = 2.0;\n",
        "pub const protocol_version = -2;\n",
        "pub const protocol_version = 1 + 1;\n",
        "pub const protocol_version = ;\n",
        "pub const protocol_version = 99999999999;\n",
    }) |source| try std.testing.expectError(error.InvalidDeclaration, parse(a, source));
}
