const std = @import("std");

pub const Constraint = enum {
    any,
    target,

    pub fn parse(text: []const u8) ?Constraint {
        return std.meta.stringToEnum(Constraint, text);
    }
};

test "parse accepts the two names and nothing else" {
    try std.testing.expectEqual(Constraint.any, Constraint.parse("any").?);
    try std.testing.expectEqual(Constraint.target, Constraint.parse("target").?);
    for ([_][]const u8{ "", "Target", "host", "any ", "linux-x86_64" }) |text| {
        try std.testing.expectEqual(@as(?Constraint, null), Constraint.parse(text));
    }
}
