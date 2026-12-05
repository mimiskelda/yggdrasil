const std = @import("std");
const Io = std.Io;

pub const default_seconds: u64 = 10 * 60;

pub const Limit = union(enum) {
    none,
    seconds: u64,

    pub fn toSeconds(self: Limit) ?u64 {
        return switch (self) {
            .none => null,
            .seconds => |s| s,
        };
    }
};

pub const RuleTimeout = struct {
    rule: []const u8,
    limit: Limit,
};

pub const Timeouts = struct {
    default: Limit = .{ .seconds = default_seconds },
    rules: []const RuleTimeout = &.{},

    pub fn resolve(self: Timeouts, rule: []const u8, target: ?Limit) ?u64 {
        if (target) |t| return t.toSeconds();
        for (self.rules) |r| {
            if (std.mem.eql(u8, r.rule, rule)) return r.limit.toSeconds();
        }
        return self.default.toSeconds();
    }

    pub fn resolveExplicit(self: Timeouts, rule: []const u8, target: ?Limit) ?u64 {
        if (target) |t| return t.toSeconds();
        for (self.rules) |r| {
            if (std.mem.eql(u8, r.rule, rule)) return r.limit.toSeconds();
        }
        return null;
    }
};

pub fn parse(text: []const u8) error{InvalidDuration}!Limit {
    if (std.mem.eql(u8, text, "none")) return .none;
    if (text.len < 2) return error.InvalidDuration;
    const unit: u64 = switch (text[text.len - 1]) {
        's' => 1,
        'm' => 60,
        'h' => 3600,
        else => return error.InvalidDuration,
    };
    const digits = text[0 .. text.len - 1];
    for (digits) |c| if (!std.ascii.isDigit(c)) return error.InvalidDuration;
    const n = std.fmt.parseInt(u64, digits, 10) catch return error.InvalidDuration;
    if (n == 0) return error.InvalidDuration;
    return .{ .seconds = std.math.mul(u64, n, unit) catch return error.InvalidDuration };
}

pub const Format = struct {
    secs: u64,

    pub fn format(self: Format, w: *Io.Writer) Io.Writer.Error!void {
        if (self.secs != 0 and self.secs % 3600 == 0) return w.print("{d}h", .{self.secs / 3600});
        if (self.secs != 0 and self.secs % 60 == 0) return w.print("{d}m", .{self.secs / 60});
        return w.print("{d}s", .{self.secs});
    }
};

pub fn fmt(secs: u64) Format {
    return .{ .secs = secs };
}

test "parse reads seconds, minutes, hours and none" {
    try std.testing.expectEqual(Limit{ .seconds = 90 }, try parse("90s"));
    try std.testing.expectEqual(Limit{ .seconds = 600 }, try parse("10m"));
    try std.testing.expectEqual(Limit{ .seconds = 7200 }, try parse("2h"));
    try std.testing.expectEqual(Limit.none, try parse("none"));
    for ([_][]const u8{ "", "m", "10", "0m", "-1m", "1.5m", "10d", " 10m", "99999999999999999999h" }) |bad| {
        try std.testing.expectError(error.InvalidDuration, parse(bad));
    }
}

test "fmt uses the largest whole unit" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("10m", try std.fmt.bufPrint(&buf, "{f}", .{fmt(600)}));
    try std.testing.expectEqualStrings("2h", try std.fmt.bufPrint(&buf, "{f}", .{fmt(7200)}));
    try std.testing.expectEqualStrings("90s", try std.fmt.bufPrint(&buf, "{f}", .{fmt(90)}));
}

test "resolve prefers the target, then its rule, then the default" {
    const t: Timeouts = .{
        .default = .{ .seconds = 600 },
        .rules = &.{ .{ .rule = "bun_run", .limit = .none }, .{ .rule = "zig_test", .limit = .{ .seconds = 1200 } } },
    };
    try std.testing.expectEqual(@as(?u64, 600), t.resolve("bun_test", null));
    try std.testing.expectEqual(@as(?u64, 1200), t.resolve("zig_test", null));
    try std.testing.expectEqual(@as(?u64, null), t.resolve("bun_run", null));
    try std.testing.expectEqual(@as(?u64, 60), t.resolve("bun_run", .{ .seconds = 60 }));
    try std.testing.expectEqual(@as(?u64, null), t.resolve("zig_test", .none));
    try std.testing.expectEqual(@as(?u64, default_seconds), (Timeouts{}).resolve("x", null));
    try std.testing.expectEqual(@as(?u64, null), t.resolveExplicit("bun_test", null));
    try std.testing.expectEqual(@as(?u64, 1200), t.resolveExplicit("zig_test", null));
    try std.testing.expectEqual(@as(?u64, 60), t.resolveExplicit("bun_test", .{ .seconds = 60 }));
}
