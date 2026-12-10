const std = @import("std");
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

test "split names a rule file's rule and rejects other names" {
    try std.testing.expectEqualStrings("genrule", split("genrule.zig").?);
    for ([_][]const u8{ "genrule.ts", "genrule.roc", ".zig", ".x.zig", "genrule.zig.orig" }) |n| try std.testing.expect(split(n) == null);
    const file = try fileNameOf(std.testing.allocator, "genrule");
    defer std.testing.allocator.free(file);
    try std.testing.expectEqualStrings("genrule.zig", file);
}
