const std = @import("std");

pub const max_count: u32 = 100;

pub const RuleAttempts = struct {
    rule: []const u8,
    count: u32,
};

pub const Attempts = struct {
    default: u32 = 1,
    rules: []const RuleAttempts = &.{},

    pub fn resolve(self: Attempts, rule: []const u8, target: ?u32) u32 {
        if (target) |t| return t;
        for (self.rules) |r| {
            if (std.mem.eql(u8, r.rule, rule)) return r.count;
        }
        return self.default;
    }
};

pub fn parse(text: []const u8) error{InvalidAttempts}!u32 {
    if (text.len == 0) return error.InvalidAttempts;
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidAttempts;
    const n = std.fmt.parseInt(u32, text, 10) catch return error.InvalidAttempts;
    return fromInt(n);
}

pub fn fromInt(n: i128) error{InvalidAttempts}!u32 {
    if (n < 1 or n > max_count) return error.InvalidAttempts;
    return @intCast(n);
}

test "parse accepts 1 through max_count written as digits" {
    try std.testing.expectEqual(@as(u32, 1), try parse("1"));
    try std.testing.expectEqual(@as(u32, 3), try parse("3"));
    try std.testing.expectEqual(@as(u32, 100), try parse("100"));
    try std.testing.expectEqual(@as(u32, 7), try parse("007"));
    for ([_][]const u8{ "", "0", "101", "-1", "+3", " 3", "3 ", "3x", "1.5", "0x3", "99999999999999999999" }) |bad| {
        try std.testing.expectError(error.InvalidAttempts, parse(bad));
    }
}

test "fromInt bounds a KDL integer to 1 through max_count" {
    try std.testing.expectEqual(@as(u32, 1), try fromInt(1));
    try std.testing.expectEqual(@as(u32, 100), try fromInt(100));
    for ([_]i128{ 0, -1, 101, std.math.maxInt(i128) }) |bad| {
        try std.testing.expectError(error.InvalidAttempts, fromInt(bad));
    }
}

test "resolve prefers the target, then its rule, then the default" {
    const a: Attempts = .{
        .default = 2,
        .rules = &.{ .{ .rule = "bun_test", .count = 3 }, .{ .rule = "zig_test", .count = 1 } },
    };
    try std.testing.expectEqual(@as(u32, 2), a.resolve("go_test", null));
    try std.testing.expectEqual(@as(u32, 3), a.resolve("bun_test", null));
    try std.testing.expectEqual(@as(u32, 1), a.resolve("zig_test", null));
    try std.testing.expectEqual(@as(u32, 5), a.resolve("zig_test", 5));
    try std.testing.expectEqual(@as(u32, 1), (Attempts{}).resolve("bun_test", null));
}
