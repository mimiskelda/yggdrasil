const std = @import("std");
const store = @import("store.zig");

const Lockfile = struct { path: []const u8, contents: []const u8 = "" };

test "onlyLockfile returns the single lock file" {
    var message: []const u8 = "";
    const got = try store.onlyLockfile(Lockfile, std.testing.allocator, "s", &.{.{ .path = "Cargo.lock" }}, &message);
    try std.testing.expectEqualStrings("Cargo.lock", got.path);
}

test "onlyLockfile names the store and every lock file it was given" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var message: []const u8 = "";
    try std.testing.expectError(error.InvalidInput, store.onlyLockfile(Lockfile, a, "npm", &.{}, &message));
    try std.testing.expectEqualStrings("store \"npm\" takes exactly one lock file and was given 0", message);
    try std.testing.expectError(error.InvalidInput, store.onlyLockfile(Lockfile, a, "npm", &.{ .{ .path = "a/bun.lock" }, .{ .path = "b/bun.lock" } }, &message));
    try std.testing.expectEqualStrings("store \"npm\" takes exactly one lock file and was given 2: a/bun.lock, b/bun.lock", message);
}

test "hash1 is Go's dirhash over the files sorted by path" {
    var files = [_]store.Entry{
        .{ .path = "b/c.txt", .sha256 = "f44e64e75f3948e9f73f8dfa94721c4ce8cbb4f265c4790c702b2d41cfbf2753" },
        .{ .path = "a.txt", .sha256 = "8ed3f6ad685b959ead7022518e1af76cd816f8e8ec7ccdda1ed4018e8f2223f8" },
    };
    const got = try store.hash1(std.testing.allocator, &files);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("h1:A9LugnV9rn8HAlJXq1LDSH4d5bxxHSFWNqvymMSyHCk=", got);
}
