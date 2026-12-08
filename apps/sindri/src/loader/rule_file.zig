const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Lang = enum {
    roc,
    zig,

    pub fn extension(self: Lang) []const u8 {
        return switch (self) {
            .roc => ".roc",
            .zig => ".zig",
        };
    }

    pub fn ofPath(path: []const u8) ?Lang {
        for (std.enums.values(Lang)) |l| if (std.mem.endsWith(u8, path, l.extension())) return l;
        return null;
    }
};

pub const zig_library_dir = "sindri-rule";

pub const Entry = struct {
    name: []const u8,
    lang: Lang,

    pub fn fileName(self: Entry, a: Allocator) Allocator.Error![]u8 {
        return fileNameOf(a, self.name, self.lang);
    }
};

pub fn fileNameOf(a: Allocator, name: []const u8, lang: Lang) Allocator.Error![]u8 {
    return std.mem.concat(a, u8, &.{ name, lang.extension() });
}

pub fn split(file_name: []const u8) ?Entry {
    const lang = Lang.ofPath(file_name) orelse return null;
    const stem = file_name[0 .. file_name.len - lang.extension().len];
    if (stem.len == 0 or stem[0] == '.') return null;
    return .{ .name = stem, .lang = lang };
}

pub fn langOf(entries: []const Entry, name: []const u8) ?Lang {
    for (entries) |e| if (std.mem.eql(u8, e.name, name)) return e.lang;
    return null;
}

pub fn uses(entries: []const Entry, lang: Lang) bool {
    for (entries) |e| if (e.lang == lang) return true;
    return false;
}

pub fn firstInBothLanguages(entries: []const Entry) ?[]const u8 {
    for (entries, 0..) |e, i| {
        for (entries[i + 1 ..]) |o| if (std.mem.eql(u8, e.name, o.name)) return e.name;
    }
    return null;
}

pub fn names(a: Allocator, entries: []const Entry) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (entries) |e| {
        if (out.items.len > 0 and std.mem.eql(u8, out.items[out.items.len - 1], e.name)) continue;
        try out.append(a, e.name);
    }
    return out.items;
}

fn lessThan(_: void, l: Entry, r: Entry) bool {
    return switch (std.mem.order(u8, l.name, r.name)) {
        .lt => true,
        .gt => false,
        .eq => @backingInt(l.lang) < @backingInt(r.lang),
    };
}

pub fn list(io: Io, a: Allocator, dir: Io.Dir) ![]const Entry {
    var out: std.ArrayList(Entry) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        const e = split(entry.name) orelse continue;
        try out.append(a, .{ .name = try a.dupe(u8, e.name), .lang = e.lang });
    }
    std.mem.sort(Entry, out.items, {}, lessThan);
    return out.items;
}

pub fn listAbs(io: Io, a: Allocator, dir_abs: []const u8) ![]const Entry {
    var dir = try Io.Dir.openDirAbsolute(io, dir_abs, .{ .iterate = true });
    defer dir.close(io);
    return list(io, a, dir);
}

test "list finds the top-level Roc and Zig rules sorted by name, skipping directories, dot-files and other files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "platform");
    try tmp.dir.createDirPath(io, "dir.zig");
    for ([_][]const u8{ "zig_test.roc", "genrule.zig", "bun_build.roc", "platform/Rule.roc", ".hidden.zig", ".zig", "README.md", "rule.zig.bak", "both.roc", "both.zig" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = try list(io, a, tmp.dir);
    const want = [_]Entry{
        .{ .name = "both", .lang = .roc },
        .{ .name = "both", .lang = .zig },
        .{ .name = "bun_build", .lang = .roc },
        .{ .name = "genrule", .lang = .zig },
        .{ .name = "zig_test", .lang = .roc },
    };
    try std.testing.expectEqual(want.len, entries.len);
    for (want, entries) |w, g| {
        try std.testing.expectEqualStrings(w.name, g.name);
        try std.testing.expectEqual(w.lang, g.lang);
    }
    try std.testing.expectEqualStrings("both", firstInBothLanguages(entries).?);
    try std.testing.expect(firstInBothLanguages(entries[1..]) == null);
    const got_names = try names(a, entries);
    try std.testing.expectEqual(@as(usize, 4), got_names.len);
    try std.testing.expectEqual(Lang.zig, langOf(entries, "genrule").?);
    try std.testing.expectEqual(Lang.roc, langOf(entries, "bun_build").?);
    try std.testing.expect(langOf(entries, "nope") == null);
    try std.testing.expect(uses(entries, .zig) and !uses(entries[2..3], .zig));
}

test "split names a rule file's rule and language and rejects other names" {
    try std.testing.expectEqualStrings("genrule", split("genrule.zig").?.name);
    try std.testing.expectEqual(Lang.zig, split("genrule.zig").?.lang);
    try std.testing.expectEqual(Lang.roc, split("Helper.roc").?.lang);
    for ([_][]const u8{ "genrule.ts", ".zig", ".x.roc", "genrule.zig.orig" }) |n| try std.testing.expect(split(n) == null);
    const file = try fileNameOf(std.testing.allocator, "genrule", .zig);
    defer std.testing.allocator.free(file);
    try std.testing.expectEqualStrings("genrule.zig", file);
}
