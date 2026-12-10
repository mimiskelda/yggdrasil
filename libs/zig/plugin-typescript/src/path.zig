const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn join(a: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (dir.len == 0) return name;
    return std.mem.concat(a, u8, &.{ dir, "/", name });
}

pub fn dirname(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |s| path[0..s] else "";
}

pub fn basename(path: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |s| path[s + 1 ..] else path;
}

pub fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

pub fn sortedUnique(a: Allocator, items: [][]const u8) Allocator.Error![]const []const u8 {
    std.mem.sort([]const u8, items, {}, lessThan);
    var out: std.ArrayList([]const u8) = .empty;
    for (items) |s| {
        if (out.items.len == 0 or !std.mem.eql(u8, out.items[out.items.len - 1], s)) try out.append(a, s);
    }
    return out.items;
}

test "join, dirname and basename treat the empty directory as the root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("bun.lock", try join(arena.allocator(), "", "bun.lock"));
    try std.testing.expectEqualStrings("apps/a/bun.lock", try join(arena.allocator(), "apps/a", "bun.lock"));
    try std.testing.expectEqualStrings("", dirname("bun.lock"));
    try std.testing.expectEqualStrings("apps/a", dirname("apps/a/bun.lock"));
    try std.testing.expectEqualStrings("bun.lock", basename("apps/a/bun.lock"));
}

test "sortedUnique sorts and drops repeats" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var items = [_][]const u8{ "b", "a", "b", "c", "a" };
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "a", "b", "c" }), try sortedUnique(arena.allocator(), &items));
}
