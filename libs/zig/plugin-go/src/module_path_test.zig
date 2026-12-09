const std = @import("std");
const testing = std.testing;
const module_path = @import("module_path.zig");

fn expectEscape(input: []const u8, expected: []const u8) !void {
    const out = try module_path.escape(testing.allocator, input);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(expected, out);
}

test "escape turns each uppercase letter into ! and its lowercase" {
    try expectEscape("github.com/BurntSushi/toml", "github.com/!burnt!sushi/toml");
    try expectEscape("github.com/Azure/AzureSDK", "github.com/!azure/!azure!s!d!k");
    try expectEscape("v1.0.0-RC.1", "v1.0.0-!r!c.1");
    try expectEscape("golang.org/x/mod", "golang.org/x/mod");
}

test "checkPath accepts Go module paths" {
    try testing.expectEqual(null, module_path.checkPath("github.com/BurntSushi/toml"));
    try testing.expectEqual(null, module_path.checkPath("gopkg.in/yaml.v3"));
    try testing.expectEqual(null, module_path.checkPath("example.com/a_b/c-d/e~f"));
}

test "checkPath rejects paths that could leave or confuse the store layout" {
    try testing.expectEqualStrings("is empty", module_path.checkPath("").?);
    try testing.expectEqualStrings("starts with /", module_path.checkPath("/etc/passwd").?);
    try testing.expectEqualStrings("has a \"..\" element", module_path.checkPath("example.com/../x").?);
    try testing.expectEqualStrings("has a \".\" element", module_path.checkPath("example.com/./x").?);
    try testing.expectEqualStrings("has an empty element", module_path.checkPath("example.com//x").?);
    try testing.expectEqualStrings("has an empty element", module_path.checkPath("example.com/x/").?);
    try testing.expectEqualStrings("contains a backslash", module_path.checkPath("example.com\\x").?);
    try testing.expectEqualStrings("contains a NUL byte", module_path.checkPath("example.com/x\x00y").?);
    try testing.expectEqualStrings("contains \"!\", which escaping reserves", module_path.checkPath("github.com/!burnt").?);
    try testing.expect(module_path.checkPath("example.com/x@v1") != null);
    try testing.expect(module_path.checkPath("example.com/caf\xc3\xa9") != null);
}

test "checkVersion accepts semantic and pseudo versions and rejects unsafe ones" {
    try testing.expectEqual(null, module_path.checkVersion("v1.2.3"));
    try testing.expectEqual(null, module_path.checkVersion("v0.0.0-20231201120000-abcdef123456"));
    try testing.expectEqual(null, module_path.checkVersion("v2.0.0+incompatible"));
    try testing.expectEqualStrings("is empty", module_path.checkVersion("").?);
    try testing.expectEqualStrings("contains /", module_path.checkVersion("v1/../../x").?);
    try testing.expectEqualStrings("is \".\" or \"..\"", module_path.checkVersion("..").?);
    try testing.expectEqualStrings("contains a backslash", module_path.checkVersion("v1\\x").?);
    try testing.expectEqualStrings("contains a NUL byte", module_path.checkVersion("v1\x00").?);
}

test "elements counts the slash-separated elements of a module path" {
    try testing.expectEqual(@as(usize, 1), module_path.elements("rsc.io"));
    try testing.expectEqual(@as(usize, 3), module_path.elements("github.com/BurntSushi/toml"));
    try testing.expectEqual(@as(usize, 4), module_path.elements("golang.org/x/tools/gopls"));
}
