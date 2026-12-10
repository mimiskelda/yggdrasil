const std = @import("std");

pub fn isHttpUrl(s: []const u8) bool {
    return std.mem.startsWith(u8, s, "https://") or std.mem.startsWith(u8, s, "http://");
}

pub fn isLowerHexSha256(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| if (!(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return false;
    return true;
}

test "isHttpUrl accepts http and https URLs only" {
    for ([_][]const u8{ "https://example.com/a.tar.gz", "http://example.com" }) |s| try std.testing.expect(isHttpUrl(s));
    for ([_][]const u8{ "", "ftp://example.com", "file:///etc/passwd", "HTTPS://example.com", "https:/example.com", "example.com" }) |s| try std.testing.expect(!isHttpUrl(s));
}

test "isLowerHexSha256 accepts exactly 64 lowercase hex digits" {
    const good = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    try std.testing.expect(isLowerHexSha256(good));
    try std.testing.expect(!isLowerHexSha256(good[1..]));
    try std.testing.expect(!isLowerHexSha256(good ++ "0"));
    try std.testing.expect(!isLowerHexSha256("0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF"));
    try std.testing.expect(!isLowerHexSha256("g" ++ good[1..]));
    try std.testing.expect(!isLowerHexSha256(""));
}
