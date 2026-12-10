const std = @import("std");
const reply = @import("reply.zig");

fn expectHandshake(input: []const u8, want: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const got = try reply.handshake(arena.allocator(), input, .{ .sync = 1, .store = 3 });
    try std.testing.expectEqualStrings(want, got);
}

test "handshake answers a plugin request with the capabilities" {
    try expectHandshake("{\"protocol\":1,\"request\":\"plugin\",\"extra\":true}", "{\"protocol\":1,\"capabilities\":{\"sync\":1,\"store\":3}}");
}

test "handshake errors carry the protocol" {
    try expectHandshake("{", "{\"protocol\":1,\"error\":\"malformed plugin request\"}");
    try expectHandshake("{\"protocol\":2,\"request\":\"plugin\"}", "{\"protocol\":1,\"error\":\"unsupported protocol\"}");
    try expectHandshake("{\"protocol\":1,\"request\":\"store\"}", "{\"protocol\":1,\"error\":\"unknown request\"}");
}

test "jsonOptions can leave out null optional fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value: struct { a: ?i64 = null, b: i64 = 2 } = .{};
    try std.testing.expectEqualStrings("{\"a\":null,\"b\":2}", try reply.json(arena.allocator(), value));
    try std.testing.expectEqualStrings("{\"b\":2}", try reply.jsonOptions(arena.allocator(), value, .{ .emit_null_optional_fields = false }));
}
