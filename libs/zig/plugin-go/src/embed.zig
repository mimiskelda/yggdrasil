const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Listing = struct {
    paths: []const []const u8,
    modules: []const []const u8 = &.{},
};

pub const Match = struct {
    files: []const []const u8,
    literals: []const []const u8,
    globs: []const []const u8,
};

pub fn resolve(a: Allocator, raw: []const u8, listing: Listing) Allocator.Error!Match {
    const all = std.mem.startsWith(u8, raw, "all:");
    const pattern = if (all) raw["all:".len..] else raw;
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, pattern, '/');
    while (it.next()) |p| try parts.append(a, p);

    var files: std.ArrayList([]const u8) = .empty;
    var direct = false;
    var tree = false;
    for (listing.paths) |rel| {
        var segs: std.ArrayList([]const u8) = .empty;
        var sit = std.mem.splitScalar(u8, rel, '/');
        while (sit.next()) |s| try segs.append(a, s);
        if (segs.items.len < parts.items.len) continue;
        const matched = for (parts.items, segs.items[0..parts.items.len]) |p, s| {
            if (!matchName(p, s)) break false;
        } else true;
        if (!matched or inNestedModule(rel, listing.modules)) continue;
        if (segs.items.len == parts.items.len) {
            direct = true;
        } else {
            if (!all and hiddenBelow(segs.items[parts.items.len..])) continue;
            tree = true;
        }
        try files.append(a, rel);
    }

    var globs: std.ArrayList([]const u8) = .empty;
    var literals: std.ArrayList([]const u8) = .empty;
    const plain = std.mem.findAny(u8, pattern, "*?[\\") == null;
    const expressible = std.mem.findAny(u8, pattern, "?[\\") == null;
    if (!expressible) {
        try literals.appendSlice(a, files.items);
    } else {
        if (direct) {
            if (plain) try literals.append(a, pattern) else try globs.append(a, pattern);
        }
        if (tree) try globs.append(a, try std.mem.concat(a, u8, &.{ pattern, "/**" }));
    }
    return .{ .files = files.items, .literals = literals.items, .globs = globs.items };
}

fn hiddenBelow(segs: []const []const u8) bool {
    for (segs) |s| {
        if (s.len > 0 and (s[0] == '.' or s[0] == '_')) return true;
    }
    return false;
}

fn inNestedModule(rel: []const u8, modules: []const []const u8) bool {
    for (modules) |m| {
        if (rel.len > m.len and std.mem.startsWith(u8, rel, m) and rel[m.len] == '/') return true;
    }
    return false;
}

pub fn matchName(pattern: []const u8, name: []const u8) bool {
    if (pattern.len == 0) return name.len == 0;
    switch (pattern[0]) {
        '*' => {
            var i: usize = 0;
            while (true) : (i += 1) {
                if (matchName(pattern[1..], name[i..])) return true;
                if (i == name.len) return false;
            }
        },
        '?' => return name.len > 0 and matchName(pattern[1..], name[utf8Len(name[0])..]),
        '[' => {
            if (name.len == 0) return false;
            const end = classEnd(pattern) orelse return false;
            if (!matchClass(pattern[1..end], name[0])) return false;
            return matchName(pattern[end + 1 ..], name[1..]);
        },
        '\\' => {
            if (pattern.len < 2 or name.len == 0 or pattern[1] != name[0]) return false;
            return matchName(pattern[2..], name[1..]);
        },
        else => return name.len > 0 and pattern[0] == name[0] and matchName(pattern[1..], name[1..]),
    }
}

fn utf8Len(first: u8) usize {
    return std.unicode.utf8ByteSequenceLength(first) catch 1;
}

fn classEnd(pattern: []const u8) ?usize {
    var i: usize = 1;
    if (i < pattern.len and pattern[i] == '^') i += 1;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == '\\') {
            i += 1;
        } else if (pattern[i] == ']' and i > 1) return i;
    }
    return null;
}

fn matchClass(class: []const u8, c: u8) bool {
    var body = class;
    const negated = body.len > 0 and body[0] == '^';
    if (negated) body = body[1..];
    var i: usize = 0;
    var hit = false;
    while (i < body.len) {
        var lo = body[i];
        if (lo == '\\' and i + 1 < body.len) {
            i += 1;
            lo = body[i];
        }
        i += 1;
        var hi = lo;
        if (i + 1 < body.len and body[i] == '-') {
            hi = body[i + 1];
            if (hi == '\\' and i + 2 < body.len) {
                hi = body[i + 2];
                i += 1;
            }
            i += 2;
        }
        if (lo <= c and c <= hi) hit = true;
    }
    return hit != negated;
}
