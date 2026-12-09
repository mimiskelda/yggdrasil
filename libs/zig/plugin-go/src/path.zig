const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn dirname(path: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, path, '/') orelse return "";
    return path[0..slash];
}

pub fn basename(path: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

pub fn join(a: Allocator, dir: []const u8, rel: []const u8) Allocator.Error![]const u8 {
    if (dir.len == 0) return rel;
    if (rel.len == 0) return dir;
    return std.mem.concat(a, u8, &.{ dir, "/", rel });
}

pub fn resolve(a: Allocator, base: []const u8, rel: []const u8) Allocator.Error!?[]const u8 {
    if (rel.len > 0 and rel[0] == '/') return null;
    var parts: std.ArrayList([]const u8) = .empty;
    var base_it = std.mem.tokenizeScalar(u8, base, '/');
    while (base_it.next()) |seg| try parts.append(a, seg);
    var it = std.mem.tokenizeAny(u8, rel, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (parts.items.len == 0) return null;
            _ = parts.pop();
            continue;
        }
        try parts.append(a, seg);
    }
    return try std.mem.join(a, "/", parts.items);
}

pub fn under(dir: []const u8, path: []const u8) ?[]const u8 {
    if (dir.len == 0) return path;
    if (std.mem.eql(u8, dir, path)) return "";
    if (path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/') return path[dir.len + 1 ..];
    return null;
}

pub fn ignoredSegment(seg: []const u8) bool {
    if (seg.len == 0) return false;
    if (seg[0] == '.' or seg[0] == '_') return true;
    return std.mem.eql(u8, seg, "testdata") or std.mem.eql(u8, seg, "vendor");
}

pub fn ignoredDir(dir: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, dir, '/');
    while (it.next()) |seg| {
        if (ignoredSegment(seg)) return true;
    }
    return false;
}

pub fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

pub fn sortedUnique(a: Allocator, items: []const []const u8) Allocator.Error![]const []const u8 {
    const copy = try a.dupe([]const u8, items);
    std.mem.sort([]const u8, copy, {}, lessThan);
    var n: usize = 0;
    for (copy) |item| {
        if (n > 0 and std.mem.eql(u8, copy[n - 1], item)) continue;
        copy[n] = item;
        n += 1;
    }
    return copy[0..n];
}

pub fn eqlList(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| {
        if (!std.mem.eql(u8, p, q)) return false;
    }
    return true;
}
