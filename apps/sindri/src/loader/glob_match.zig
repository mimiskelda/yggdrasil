const std = @import("std");

pub const skipped_dir_names = [_][]const u8{ "node_modules", "sindri-out" };

pub const Glob = struct {
    patterns: []const []const u8,
    excludes: []const []const u8,

    pub fn matchesPath(self: Glob, path: []const u8) bool {
        var segs = std.mem.splitScalar(u8, path, '/');
        while (segs.next()) |seg| {
            if (segs.peek() == null) break;
            for (skipped_dir_names) |n| if (std.mem.eql(u8, seg, n)) return false;
        }
        for (self.excludes) |e| if (match(e, path)) return false;
        for (self.patterns) |p| if (match(p, path)) return true;
        return false;
    }
};

pub fn match(pattern: []const u8, path: []const u8) bool {
    var pat_segs: [64][]const u8 = undefined;
    var path_segs: [64][]const u8 = undefined;

    const pat_len = splitSegments(pattern, &pat_segs) orelse return matchFallback(pattern, path);
    const path_len = splitSegments(path, &path_segs) orelse return matchFallback(pattern, path);

    return matchSegments(pat_segs[0..pat_len], path_segs[0..path_len]);
}

fn splitSegments(input: []const u8, out: [][]const u8) ?usize {
    if (input.len == 0) return 0;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, input, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        if (count >= out.len) return null;
        out[count] = seg;
        count += 1;
    }
    return count;
}

fn matchSegments(pat: []const []const u8, path: []const []const u8) bool {
    var pi: usize = 0;
    var si: usize = 0;
    var star_pi: ?usize = null;
    var star_si: usize = 0;

    while (si < path.len) {
        if (pi < pat.len and std.mem.eql(u8, pat[pi], "**")) {
            star_pi = pi;
            star_si = si;
            pi += 1;
        } else if (pi < pat.len and matchSegment(pat[pi], path[si])) {
            pi += 1;
            si += 1;
        } else if (star_pi) |sp| {
            star_si += 1;
            si = star_si;
            pi = sp + 1;
        } else {
            return false;
        }
    }

    while (pi < pat.len and std.mem.eql(u8, pat[pi], "**")) {
        pi += 1;
    }
    return pi == pat.len;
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

fn matchFallback(pattern: []const u8, path: []const u8) bool {
    return std.mem.eql(u8, pattern, path);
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
