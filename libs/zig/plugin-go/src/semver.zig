const std = @import("std");

const Parts = struct {
    major: []const u8,
    minor: []const u8,
    patch: []const u8,
    pre: []const u8,
};

fn number(s: []const u8, i: *usize) ?[]const u8 {
    const start = i.*;
    while (i.* < s.len and std.ascii.isDigit(s[i.*])) i.* += 1;
    const n = s[start..i.*];
    if (n.len == 0 or (n.len > 1 and n[0] == '0')) return null;
    return n;
}

fn identifiers(s: []const u8, numeric_leading_zero_ok: bool) bool {
    if (s.len == 0) return false;
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |id| {
        if (id.len == 0) return false;
        var all_digits = true;
        for (id) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
            if (!std.ascii.isDigit(c)) all_digits = false;
        }
        if (!numeric_leading_zero_ok and all_digits and id.len > 1 and id[0] == '0') return false;
    }
    return true;
}

fn parse(v: []const u8) ?Parts {
    if (v.len < 2 or v[0] != 'v') return null;
    var i: usize = 1;
    var p: Parts = .{ .major = number(v, &i) orelse return null, .minor = "0", .patch = "0", .pre = "" };
    if (i == v.len) return p;
    if (v[i] != '.') return null;
    i += 1;
    p.minor = number(v, &i) orelse return null;
    if (i == v.len) return p;
    if (v[i] != '.') return null;
    i += 1;
    p.patch = number(v, &i) orelse return null;
    if (i < v.len and v[i] == '-') {
        const end = std.mem.findScalarPos(u8, v, i, '+') orelse v.len;
        p.pre = v[i + 1 .. end];
        if (!identifiers(p.pre, false)) return null;
        i = end;
    }
    if (i < v.len) {
        if (v[i] != '+' or !identifiers(v[i + 1 ..], true)) return null;
    }
    return p;
}

pub fn isValid(v: []const u8) bool {
    return parse(v) != null;
}

fn compareNumber(x: []const u8, y: []const u8) std.math.Order {
    if (x.len != y.len) return std.math.order(x.len, y.len);
    return std.mem.order(u8, x, y);
}

fn isNumeric(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn comparePre(x: []const u8, y: []const u8) std.math.Order {
    if (std.mem.eql(u8, x, y)) return .eq;
    if (x.len == 0) return .gt;
    if (y.len == 0) return .lt;
    var xi = std.mem.splitScalar(u8, x, '.');
    var yi = std.mem.splitScalar(u8, y, '.');
    while (true) {
        const xs = xi.next();
        const ys = yi.next();
        if (xs == null and ys == null) return .eq;
        if (xs == null) return .lt;
        if (ys == null) return .gt;
        const xn = isNumeric(xs.?);
        const yn = isNumeric(ys.?);
        const o: std.math.Order = if (xn and yn)
            compareNumber(xs.?, ys.?)
        else if (xn)
            .lt
        else if (yn)
            .gt
        else
            std.mem.order(u8, xs.?, ys.?);
        if (o != .eq) return o;
    }
}

pub fn compare(x: []const u8, y: []const u8) std.math.Order {
    const px = parse(x);
    const py = parse(y);
    if (px == null and py == null) return .eq;
    if (px == null) return .lt;
    if (py == null) return .gt;
    const a = px.?;
    const b = py.?;
    for ([_][2][]const u8{ .{ a.major, b.major }, .{ a.minor, b.minor }, .{ a.patch, b.patch } }) |pair| {
        const o = compareNumber(pair[0], pair[1]);
        if (o != .eq) return o;
    }
    return comparePre(a.pre, b.pre);
}

pub fn max(x: []const u8, y: []const u8) []const u8 {
    return if (compare(x, y) == .lt) y else x;
}

pub fn atLeast(go_version: ?[]const u8, major: u32, minor: u32) bool {
    const v = go_version orelse return false;
    var it = std.mem.splitScalar(u8, v, '.');
    const ma = std.fmt.parseInt(u32, it.next() orelse return false, 10) catch return false;
    const mi_text = it.next() orelse "0";
    var end: usize = 0;
    while (end < mi_text.len and std.ascii.isDigit(mi_text[end])) end += 1;
    const mi = std.fmt.parseInt(u32, mi_text[0..end], 10) catch return false;
    return ma > major or (ma == major and mi >= minor);
}
