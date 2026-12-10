const std = @import("std");
const glob = @import("glob.zig");

const expect = std.testing.expect;

test "match handles ** across directories and * and ? within a segment" {
    try expect(glob.match("src/**/*.rs", "src/lib.rs"));
    try expect(glob.match("src/**/*.rs", "src/a/b/c.rs"));
    try expect(!glob.match("src/**/*.rs", "tests/a.rs"));
    try expect(!glob.match("src/*.rs", "src/a/b.rs"));
    try expect(glob.match("libs/*", "libs/kdl"));
    try expect(!glob.match("libs/*", "libs/zig/kdl"));
    try expect(glob.match("pkg/?", "pkg/a"));
    try expect(!glob.match("pkg/?", "pkg/ab"));
    try expect(glob.match("**", ""));
    try expect(glob.match("a//b/", "a/b"));
}

fn repeat(buf: []u8, unit: []const u8, n: usize, tail: []const u8) []const u8 {
    var len: usize = 0;
    for (0..n) |_| {
        @memcpy(buf[len..][0..unit.len], unit);
        len += unit.len;
    }
    @memcpy(buf[len..][0..tail.len], tail);
    return buf[0 .. len + tail.len];
}

test "match gives the same answers for paths and patterns beyond 64 segments" {
    var path_buf: [256]u8 = undefined;
    const deep = repeat(&path_buf, "d/", 70, "x.rs");
    try expect(glob.match("**", deep));
    try expect(glob.match("d/**/*.rs", deep));
    try expect(glob.match("**/x.rs", deep));
    try expect(!glob.match("**/*.ts", deep));
    try expect(!glob.match("e/**", deep));

    var pat_buf: [256]u8 = undefined;
    const pattern = repeat(&pat_buf, "**/", 70, "*.ts");
    try expect(glob.match(pattern, "a/b.ts"));
    try expect(!glob.match(pattern, "a/b.rs"));
}
