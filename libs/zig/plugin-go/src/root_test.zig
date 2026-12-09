const std = @import("std");
const testing = std.testing;
const root = @import("root.zig");

fn call(input: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(expected, try root.plugin(arena.allocator(), input));
}

test "plugin request answers sync 1, store 3 and affected 1" {
    try call("{\"protocol\":1,\"request\":\"plugin\"}", "{\"protocol\":1,\"capabilities\":{\"sync\":1,\"store\":3,\"affected\":1}}");
}

test "plugin request rejects another protocol, another request and malformed JSON" {
    try call("{\"protocol\":2,\"request\":\"plugin\"}", "{\"protocol\":1,\"error\":\"unsupported protocol\"}");
    try call("{\"protocol\":1,\"request\":\"resolve\"}", "{\"protocol\":1,\"error\":\"unknown request\"}");
    try call("{", "{\"protocol\":1,\"error\":\"malformed plugin request\"}");
}
