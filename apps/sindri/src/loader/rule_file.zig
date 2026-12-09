const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const extension = ".zig";

pub const zig_library_dir = "sindri-rule";

pub fn fileNameOf(a: Allocator, name: []const u8) Allocator.Error![]u8 {
    return std.mem.concat(a, u8, &.{ name, extension });
}

pub fn split(file_name: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, file_name, extension)) return null;
    const stem = file_name[0 .. file_name.len - extension.len];
    if (stem.len == 0 or stem[0] == '.') return null;
    return stem;
}

pub fn contains(rules: []const []const u8, name: []const u8) bool {
    for (rules) |r| if (std.mem.eql(u8, r, name)) return true;
    return false;
}

fn lessThan(_: void, l: []const u8, r: []const u8) bool {
    return std.mem.order(u8, l, r) == .lt;
}

pub fn list(io: Io, a: Allocator, dir: Io.Dir) ![]const []const u8 {
    var rules: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (split(entry.name)) |name| try rules.append(a, try a.dupe(u8, name));
    }
    std.mem.sort([]const u8, rules.items, {}, lessThan);
    return rules.items;
}

pub fn listAbs(io: Io, a: Allocator, dir_abs: []const u8) ![]const []const u8 {
    var dir = try Io.Dir.openDirAbsolute(io, dir_abs, .{ .iterate = true });
    defer dir.close(io);
    return list(io, a, dir);
}

test "list finds the top-level Zig rules sorted by name, skipping directories, dot-files and other files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.createDirPath(io, "dir.zig");
    for ([_][]const u8{ "zig_test.zig", "genrule.zig", "sub/nested.zig", ".hidden.zig", ".zig", "README.md", "rule.zig.bak" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rules = try list(io, arena.allocator(), tmp.dir);
    const want = [_][]const u8{ "genrule", "zig_test" };
    try std.testing.expectEqual(want.len, rules.len);
    for (want, rules) |w, g| try std.testing.expectEqualStrings(w, g);
    try std.testing.expect(contains(rules, "genrule") and !contains(rules, "nested"));
}

test "split names a rule file's rule and rejects other names" {
    try std.testing.expectEqualStrings("genrule", split("genrule.zig").?);
    for ([_][]const u8{ "genrule.ts", "genrule.roc", ".zig", ".x.zig", "genrule.zig.orig" }) |n| try std.testing.expect(split(n) == null);
    const file = try fileNameOf(std.testing.allocator, "genrule");
    defer std.testing.allocator.free(file);
    try std.testing.expectEqualStrings("genrule.zig", file);
}
