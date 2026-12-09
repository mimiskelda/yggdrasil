const std = @import("std");
const testing = std.testing;
const go_sum = @import("go_sum.zig");

const toml_zip = "h1:dRaEfpa2VI55EwlIW72hMRHdWouJeRF7TPYhI+AUQjk=";
const toml_mod = "h1:ukJfTF/6rtPPRCnwkur4qwRxa8vTRFBF0uk2lLoLwho=";

fn expectError(contents: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var message: []const u8 = "";
    try testing.expectError(error.InvalidInput, go_sum.parse(arena.allocator(), "app/go.sum", contents, &message));
    try testing.expectEqualStrings(expected, message);
}

test "parse reads module and go.mod pins with their line numbers, skipping blank lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var message: []const u8 = "";
    const pins = try go_sum.parse(arena.allocator(), "go.sum", "\ngithub.com/BurntSushi/toml v1.6.0 " ++ toml_zip ++ "\r\n  \n" ++
        "github.com/BurntSushi/toml v1.6.0/go.mod " ++ toml_mod ++ "\n", &message);
    try testing.expectEqual(@as(usize, 2), pins.len);
    try testing.expectEqualStrings("github.com/BurntSushi/toml", pins[0].module);
    try testing.expectEqualStrings("v1.6.0", pins[0].version);
    try testing.expectEqual(go_sum.Kind.zip, pins[0].kind);
    try testing.expectEqualStrings(toml_zip, pins[0].hash);
    try testing.expectEqual(@as(usize, 2), pins[0].line);
    try testing.expectEqualStrings("v1.6.0", pins[1].version);
    try testing.expectEqual(go_sum.Kind.mod, pins[1].kind);
    try testing.expectEqualStrings(toml_mod, pins[1].hash);
    try testing.expectEqual(@as(usize, 4), pins[1].line);
}

test "parse accepts an empty lock file" {
    var message: []const u8 = "";
    try testing.expectEqual(@as(usize, 0), (try go_sum.parse(testing.allocator, "go.work.sum", "", &message)).len);
    try testing.expectEqual(@as(usize, 0), (try go_sum.parse(testing.allocator, "go.work.sum", "\n\n", &message)).len);
}

test "parse names file and line of a line without three fields" {
    const want = "app/go.sum:2: malformed line: want \"<module> <version> h1:<hash>\" or \"<module> <version>/go.mod h1:<hash>\"";
    try expectError("rsc.io/quote v1.5.2 " ++ toml_zip ++ "\nrsc.io/quote v1.5.2\n", want);
    try expectError("\nrsc.io/quote v1.5.2 " ++ toml_zip ++ " extra\n", want);
    try expectError("\nrsc.io/quote\n", want);
}

test "parse rejects a hash that is not h1" {
    try expectError("rsc.io/quote v1.5.2/go.mod h2:abc=\n", "app/go.sum:1: hash \"h2:abc=\" of rsc.io/quote v1.5.2/go.mod is not an h1: hash");
}

test "parse rejects an h1 hash that is not base64 of 32 bytes" {
    try expectError("rsc.io/quote v1.5.2 h1:abc=\n", "app/go.sum:1: hash \"h1:abc=\" of rsc.io/quote v1.5.2 is not the standard base64 of a sha256 digest");
    try expectError("rsc.io/quote v1.5.2 h1:dRaEfpa2VI55EwlIW72hMRHdWouJeRF7TPYhI-AUQjk=\n", "app/go.sum:1: hash \"h1:dRaEfpa2VI55EwlIW72hMRHdWouJeRF7TPYhI-AUQjk=\" of rsc.io/quote v1.5.2 is not the standard base64 of a sha256 digest");
}

test "parse rejects unsafe module paths and versions naming the line" {
    try expectError("\n\nexample.com/../../etc v1.0.0 " ++ toml_zip ++ "\n", "app/go.sum:3: invalid module path \"example.com/../../etc\": it has a \"..\" element");
    try expectError("/abs v1.0.0 " ++ toml_zip ++ "\n", "app/go.sum:1: invalid module path \"/abs\": it starts with /");
    try expectError("example.com/a\\b v1.0.0 " ++ toml_zip ++ "\n", "app/go.sum:1: invalid module path \"example.com/a\\b\": it contains a backslash");
    try expectError("example.com/a v1/../x " ++ toml_zip ++ "\n", "app/go.sum:1: invalid version \"v1/../x\" of example.com/a: it contains /");
    try expectError("example.com/a ../go.mod " ++ toml_zip ++ "\n", "app/go.sum:1: invalid version \"..\" of example.com/a: it is \".\" or \"..\"");
    try expectError("example.com/a /go.mod " ++ toml_zip ++ "\n", "app/go.sum:1: invalid version \"\" of example.com/a: it is empty");
}
