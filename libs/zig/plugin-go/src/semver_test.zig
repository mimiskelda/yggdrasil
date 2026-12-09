const std = @import("std");
const testing = std.testing;
const semver = @import("semver.zig");

test "versions order by number, a release above its prereleases, pseudo-versions as prereleases" {
    const ordered = [_][]const u8{
        "v0.0.0-20170915032832-14c0d48ead0c",
        "v0.3.0",
        "v1.0.0-alpha",
        "v1.0.0-alpha.1",
        "v1.0.0-alpha.beta",
        "v1.0.0-beta.2",
        "v1.0.0-beta.11",
        "v1.0.0-rc.1",
        "v1.0.0",
        "v1.2.3",
        "v1.10.0",
        "v2.0.0+incompatible",
        "v10.0.0",
    };
    for (ordered[0 .. ordered.len - 1], ordered[1..]) |x, y| {
        try testing.expectEqual(std.math.Order.lt, semver.compare(x, y));
        try testing.expectEqual(std.math.Order.gt, semver.compare(y, x));
    }
    try testing.expectEqual(std.math.Order.eq, semver.compare("v1.2.3+meta", "v1.2.3"));
    try testing.expectEqual(std.math.Order.eq, semver.compare("v1", "v1.0.0"));
    try testing.expectEqualStrings("v1.10.0", semver.max("v1.9.0", "v1.10.0"));
}

test "invalid versions are below every valid one and equal to each other" {
    for ([_][]const u8{ "1.0.0", "v01.0.0", "v1.0.0-", "v1.0.0-01", "none", "" }) |bad| {
        try testing.expect(!semver.isValid(bad));
        try testing.expectEqual(std.math.Order.lt, semver.compare(bad, "v0.0.0"));
        try testing.expectEqual(std.math.Order.eq, semver.compare(bad, "junk"));
    }
}

test "go directive versions compare against a minimum" {
    try testing.expect(semver.atLeast("1.17", 1, 17));
    try testing.expect(semver.atLeast("1.21.3", 1, 17));
    try testing.expect(semver.atLeast("1.22rc1", 1, 17));
    try testing.expect(!semver.atLeast("1.16", 1, 17));
    try testing.expect(!semver.atLeast(null, 1, 17));
}
