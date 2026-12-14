const std = @import("std");
const Allocator = std.mem.Allocator;
const glob = @import("glob.zig");
const reply = @import("reply.zig");

pub const protocol_version = 3;

pub const Kind = enum { required, default, existing };

pub const any_rule = "*";

pub const Rule = struct {
    rule: []const u8,
    kind: Kind,
    name: ?[]const u8 = null,
    when: []const u8,
};

pub const OptionType = enum { string, strings, bool };

pub const Option = struct {
    name: []const u8,
    type: OptionType,
    about: []const u8,
};

pub const Skip = struct {
    rule: []const u8,
    in: []const []const u8,
};

pub const Skips = struct {
    list: []const Skip = &.{},

    pub fn has(self: Skips, rule: []const u8, dir: []const u8) bool {
        for (self.list) |s| {
            if (!std.mem.eql(u8, s.rule, rule)) continue;
            for (s.in) |pattern| if (glob.match(pattern, dir)) return true;
        }
        return false;
    }
};

pub const Declaration = struct {
    files: []const []const u8,
    paths: ?[]const []const u8 = null,
    rules: []const Rule,
    options: []const Option = &.{},
};

pub fn declare(a: Allocator, declaration: Declaration) Allocator.Error![]const u8 {
    return reply.jsonOptions(a, .{
        .protocol = protocol_version,
        .files = declaration.files,
        .paths = declaration.paths,
        .rules = declaration.rules,
        .options = declaration.options,
    }, .{ .emit_null_optional_fields = false });
}

pub fn failure(a: Allocator, message: []const u8) Allocator.Error![]const u8 {
    return reply.json(a, .{ .protocol = protocol_version, .@"error" = message });
}
