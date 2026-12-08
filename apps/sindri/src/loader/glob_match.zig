const std = @import("std");

pub const skipped_dir_names = [_][]const u8{ "node_modules", "sindri-out" };

pub fn isSkippedDirName(name: []const u8) bool {
    for (skipped_dir_names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

pub const Glob = struct {
    patterns: []const []const u8,
    excludes: []const []const u8,

    pub fn matchesPath(self: Glob, path: []const u8) bool {
        var segs = std.mem.splitScalar(u8, path, '/');
        while (segs.next()) |seg| {
            if (segs.peek() == null) break;
            if (isSkippedDirName(seg)) return false;
        }
        for (self.excludes) |e| if (match(e, path)) return false;
        for (self.patterns) |p| if (match(p, path)) return true;
        return false;
    }
};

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
        const end = std.mem.indexOfScalarPos(u8, input, start, '/') orelse input.len;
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

test "glob matching across layers and source trees" {
    try std.testing.expect(match("libs/**", "libs/zig/kdl"));
    try std.testing.expect(match("libs/**", "libs/ts/result"));
    try std.testing.expect(match("libs/**", "libs"));
    try std.testing.expect(!match("libs/**", "apps/sindri"));
    try std.testing.expect(!match("libs/**", "libs2/foo"));

    try std.testing.expect(match("src/**/*.zig", "src/main.zig"));
    try std.testing.expect(match("src/**/*.zig", "src/loader/select.zig"));
    try std.testing.expect(match("src/**/*.zig", "src/a/b/c/d.zig"));
    try std.testing.expect(!match("src/**/*.zig", "src/main.rs"));
    try std.testing.expect(!match("src/**/*.zig", "tests/main.zig"));

    try std.testing.expect(match("src/*.zig", "src/main.zig"));
    try std.testing.expect(!match("src/*.zig", "src/sub/main.zig"));

    try std.testing.expect(match("foo/?.zig", "foo/a.zig"));
    try std.testing.expect(!match("foo/?.zig", "foo/ab.zig"));
}

test "Glob.matchesPath applies excludes and never looks inside skipped directories" {
    const g: Glob = .{ .patterns = &.{ "stacks/*/*/*", "**/*.ts" }, .excludes = &.{"**/README.md"} };
    try std.testing.expect(g.matchesPath("stacks/a/b/index.ts"));
    try std.testing.expect(g.matchesPath("stacks/a/b/Pulumi.yaml"));
    try std.testing.expect(g.matchesPath("x/y.ts"));
    try std.testing.expect(!g.matchesPath("stacks/a/b/README.md"));
    try std.testing.expect(!g.matchesPath("stacks/a/b/c/d.yaml"));
    try std.testing.expect(!g.matchesPath("x/node_modules/y.ts"));
    try std.testing.expect(!g.matchesPath("sindri-out/y.ts"));
}

test "glob matching gives the same answer beyond 64 segments" {
    var path_buf: [2 * 70 + 8]u8 = undefined;
    var len: usize = 0;
    for (0..70) |_| {
        path_buf[len] = 'd';
        path_buf[len + 1] = '/';
        len += 2;
    }
    @memcpy(path_buf[len..][0..5], "x.zig");
    len += 5;
    const deep = path_buf[0..len];
    try std.testing.expect(match("**", deep));
    try std.testing.expect(match("d/**/*.zig", deep));
    try std.testing.expect(match("**/x.zig", deep));
    try std.testing.expect(!match("**/*.ts", deep));
    try std.testing.expect(!match("e/**", deep));
    try std.testing.expect(match(deep, deep));

    var pat_buf: [3 * 70 + 4]u8 = undefined;
    var plen: usize = 0;
    for (0..70) |_| {
        @memcpy(pat_buf[plen..][0..3], "**/");
        plen += 3;
    }
    @memcpy(pat_buf[plen..][0..4], "*.ts");
    plen += 4;
    try std.testing.expect(match(pat_buf[0..plen], "a/b.ts"));
    try std.testing.expect(!match(pat_buf[0..plen], "a/b.zig"));
}
