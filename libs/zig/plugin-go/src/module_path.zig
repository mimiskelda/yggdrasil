const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_elements = 16;

pub fn checkPath(path: []const u8) ?[]const u8 {
    if (path.len == 0) return "is empty";
    if (badByte(path, "-._~/")) |reason| return reason;
    if (path[0] == '/') return "starts with /";
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |elem| {
        if (elem.len == 0) return "has an empty element";
        if (std.mem.eql(u8, elem, ".")) return "has a \".\" element";
        if (std.mem.eql(u8, elem, "..")) return "has a \"..\" element";
    }
    return null;
}

pub fn checkVersion(version: []const u8) ?[]const u8 {
    if (version.len == 0) return "is empty";
    if (badByte(version, "-._~+/")) |reason| return reason;
    if (std.mem.findScalar(u8, version, '/') != null) return "contains /";
    if (std.mem.eql(u8, version, ".") or std.mem.eql(u8, version, "..")) return "is \".\" or \"..\"";
    return null;
}

fn badByte(s: []const u8, allowed: []const u8) ?[]const u8 {
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, allowed, c) != null) continue;
        return switch (c) {
            0 => "contains a NUL byte",
            '\\' => "contains a backslash",
            '!' => "contains \"!\", which escaping reserves",
            else => if (c < 0x80) "contains a character Go does not allow in module paths and versions" else "contains a non-ASCII byte",
        };
    }
    return null;
}

pub fn escape(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var upper: usize = 0;
    for (s) |c| {
        if (std.ascii.isUpper(c)) upper += 1;
    }
    const out = try a.alloc(u8, s.len + upper);
    var i: usize = 0;
    for (s) |c| {
        if (std.ascii.isUpper(c)) {
            out[i] = '!';
            out[i + 1] = std.ascii.toLower(c);
            i += 2;
        } else {
            out[i] = c;
            i += 1;
        }
    }
    return out;
}

pub fn elements(path: []const u8) usize {
    return std.mem.countScalar(u8, path, '/') + 1;
}
