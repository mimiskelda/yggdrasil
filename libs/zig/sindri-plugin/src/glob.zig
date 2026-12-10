const std = @import("std");

pub fn match(pattern: []const u8, path: []const u8) bool {
    var pi: usize = 0;
    var si: usize = 0;
    var star_pi: ?usize = null;
    var star_si: usize = 0;

    while (true) {
        var next_si = si;
        const seg = nextSegment(path, &next_si) orelse break;
        var next_pi = pi;
        const pat = nextSegment(pattern, &next_pi);
        if (pat != null and std.mem.eql(u8, pat.?, "**")) {
            star_pi = next_pi;
            star_si = si;
            pi = next_pi;
        } else if (pat != null and matchSegment(pat.?, seg)) {
            pi = next_pi;
            si = next_si;
        } else if (star_pi) |sp| {
            _ = nextSegment(path, &star_si);
            si = star_si;
            pi = sp;
        } else {
            return false;
        }
    }

    while (nextSegment(pattern, &pi)) |pat| {
        if (!std.mem.eql(u8, pat, "**")) return false;
    }
    return true;
}

fn nextSegment(input: []const u8, pos: *usize) ?[]const u8 {
    while (pos.* < input.len) {
        const start = pos.*;
        const end = std.mem.findScalarPos(u8, input, start, '/') orelse input.len;
        pos.* = if (end < input.len) end + 1 else end;
        if (end > start) return input[start..end];
    }
    return null;
}

pub fn matchSegment(pattern: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;

    while (ti < text.len) {
        if (pi < pattern.len and pattern[pi] == '*') {
            star_pi = pi;
            star_ti = ti;
            pi += 1;
        } else if (pi < pattern.len and (pattern[pi] == '?' or pattern[pi] == text[ti])) {
            pi += 1;
            ti += 1;
        } else if (star_pi) |sp| {
            star_ti += 1;
            ti = star_ti;
            pi = sp + 1;
        } else {
            return false;
        }
    }

    while (pi < pattern.len and pattern[pi] == '*') {
        pi += 1;
    }
    return pi == pattern.len;
}
