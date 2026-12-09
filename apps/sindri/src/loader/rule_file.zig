const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const extension = ".zig";

pub const roc_extension = ".roc";

pub const zig_library_dir = "sindri-rule";

pub fn fileNameOf(a: Allocator, name: []const u8) Allocator.Error![]u8 {
    return std.mem.concat(a, u8, &.{ name, extension });
}

pub fn split(file_name: []const u8) ?[]const u8 {
    return stemOf(file_name, extension);
}

fn stemOf(file_name: []const u8, ext: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, file_name, ext)) return null;
    const stem = file_name[0 .. file_name.len - ext.len];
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

pub const Listing = struct {
    rules: []const []const u8,
    first_roc: ?[]const u8,
};

pub fn scan(io: Io, a: Allocator, dir: Io.Dir) !Listing {
    var rules: std.ArrayList([]const u8) = .empty;
    var first_roc: ?[]const u8 = null;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (split(entry.name)) |name| {
            try rules.append(a, try a.dupe(u8, name));
        } else if (stemOf(entry.name, roc_extension) != null) {
            if (first_roc == null or lessThan({}, entry.name, first_roc.?)) first_roc = try a.dupe(u8, entry.name);
        }
    }
    std.mem.sort([]const u8, rules.items, {}, lessThan);
    return .{ .rules = rules.items, .first_roc = first_roc };
}

pub fn list(io: Io, a: Allocator, dir: Io.Dir) ![]const []const u8 {
    return (try scan(io, a, dir)).rules;
}

pub fn scanAbs(io: Io, a: Allocator, dir_abs: []const u8) !Listing {
    var dir = try Io.Dir.openDirAbsolute(io, dir_abs, .{ .iterate = true });
    defer dir.close(io);
    return scan(io, a, dir);
}

pub fn listAbs(io: Io, a: Allocator, dir_abs: []const u8) ![]const []const u8 {
    return (try scanAbs(io, a, dir_abs)).rules;
}

test "scan finds the top-level Zig rules sorted by name and the first Roc file, skipping directories, dot-files and other files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "platform");
    try tmp.dir.createDirPath(io, "dir.zig");
    try tmp.dir.createDirPath(io, "dir.roc");
    for ([_][]const u8{ "zig_test.roc", "genrule.zig", "bun_build.roc", "platform/Rule.roc", ".hidden.zig", ".a.roc", ".zig", "README.md", "rule.zig.bak", "zig_test.zig" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const listing = try scan(io, a, tmp.dir);
    const want = [_][]const u8{ "genrule", "zig_test" };
    try std.testing.expectEqual(want.len, listing.rules.len);
    for (want, listing.rules) |w, g| try std.testing.expectEqualStrings(w, g);
    try std.testing.expectEqualStrings("bun_build.roc", listing.first_roc.?);
    try std.testing.expect(contains(listing.rules, "genrule") and !contains(listing.rules, "bun_build"));

    try tmp.dir.deleteFile(io, "zig_test.roc");
    try tmp.dir.deleteFile(io, "bun_build.roc");
    try std.testing.expect((try scan(io, a, tmp.dir)).first_roc == null);
}

test "split names a rule file's rule and rejects other names" {
    try std.testing.expectEqualStrings("genrule", split("genrule.zig").?);
    for ([_][]const u8{ "genrule.ts", "genrule.roc", ".zig", ".x.zig", "genrule.zig.orig" }) |n| try std.testing.expect(split(n) == null);
    const file = try fileNameOf(std.testing.allocator, "genrule");
    defer std.testing.allocator.free(file);
    try std.testing.expectEqualStrings("genrule.zig", file);
}
