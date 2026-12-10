const std = @import("std");
const root = @import("root.zig");
const Context = root.Context;
const Error = root.Error;
const Input = root.Input;
const Value = std.json.Value;

pub fn get(input: Input, key: []const u8) ?Value {
    for (input.attrs) |a| if (std.mem.eql(u8, a.key, key)) return a.value;
    return null;
}

pub fn has(input: Input, key: []const u8) bool {
    return get(input, key) != null;
}

pub fn string(input: Input, key: []const u8) ?[]const u8 {
    return switch (get(input, key) orelse return null) {
        .string => |s| s,
        .array => |a| if (a.items.len == 1 and a.items[0] == .string) a.items[0].string else null,
        else => null,
    };
}

pub fn stringOr(input: Input, key: []const u8, default: []const u8) []const u8 {
    return string(input, key) orelse default;
}

pub fn requiredString(ctx: *Context, input: Input, key: []const u8) Error![]const u8 {
    if (!has(input, key)) return ctx.fail("missing required string attribute '{s}'", .{key});
    return string(input, key) orelse ctx.fail("attribute '{s}' must be a string", .{key});
}

pub const StrictError = error{ Absent, NotAString };

pub fn strictString(input: Input, key: []const u8) StrictError![]const u8 {
    return switch (get(input, key) orelse return error.Absent) {
        .string => |s| s,
        else => error.NotAString,
    };
}

pub fn stringList(ctx: *Context, input: Input, key: []const u8) Error![]const []const u8 {
    const value = get(input, key) orelse return ctx.fail("missing required attribute '{s}'", .{key});
    return try rawStrings(ctx, value) orelse ctx.fail("attribute '{s}' must be a string or a list of strings", .{key});
}

pub fn optionalStringList(ctx: *Context, input: Input, key: []const u8) Error![]const []const u8 {
    const value = get(input, key) orelse return &.{};
    return try rawStrings(ctx, value) orelse ctx.fail("attribute '{s}' must be a string or a list of strings", .{key});
}

pub fn boolOr(ctx: *Context, input: Input, key: []const u8, default: bool) Error!bool {
    return switch (get(input, key) orelse return default) {
        .bool => |b| b,
        else => ctx.fail("attribute '{s}' must be a boolean", .{key}),
    };
}

pub fn reject(ctx: *Context, input: Input, key: []const u8, message: []const u8) Error!void {
    if (has(input, key)) return ctx.fail("{s}", .{message});
}

pub fn checkMoved(ctx: *Context, input: Input, check_rule: []const u8) Error!void {
    if (has(input, "check")) return ctx.fail("attribute 'check' is gone: use the `{s}` rule for the check", .{check_rule});
}

pub fn alwaysChecks(ctx: *Context, input: Input, rule: []const u8) Error!void {
    if (has(input, "check")) return ctx.fail("`{s}` always checks; remove `check`", .{rule});
}

fn rawStrings(ctx: *Context, value: Value) Error!?[]const []const u8 {
    switch (value) {
        .string => |s| return try ctx.list([]const u8, &.{s}),
        .array => |a| {
            const out = try ctx.arena.alloc([]const u8, a.items.len);
            for (a.items, out) |item, *o| o.* = switch (item) {
                .string => |s| s,
                else => return null,
            };
            return out;
        },
        else => return null,
    }
}

const testing = @import("testing.zig");

test "string reads a string or a one-string list, strictString only a string" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const sample = try t.withAttrs(.{}, &.{
        .{ "s", testing.str("one") },
        .{ "single", try t.strs(&.{"only"}) },
        .{ "pair", try t.strs(&.{ "a", "b" }) },
        .{ "num", testing.num("3") },
        .{ "nul", .null },
        .{ "dup", testing.str("first") },
        .{ "dup", testing.str("second") },
    });
    try std.testing.expectEqualStrings("one", string(sample, "s").?);
    try std.testing.expectEqualStrings("only", string(sample, "single").?);
    try std.testing.expectEqual(@as(?[]const u8, null), string(sample, "pair"));
    try std.testing.expectEqual(@as(?[]const u8, null), string(sample, "num"));
    try std.testing.expectEqualStrings("first", string(sample, "dup").?);
    try std.testing.expectEqualStrings("dflt", stringOr(sample, "missing", "dflt"));
    try std.testing.expectEqualStrings("one", try strictString(sample, "s"));
    try std.testing.expectError(error.NotAString, strictString(sample, "single"));
    try std.testing.expectError(error.NotAString, strictString(sample, "nul"));
    try std.testing.expectError(error.Absent, strictString(sample, "missing"));
    try std.testing.expectEqualStrings("only", try requiredString(&t.ctx, sample, "single"));
    try std.testing.expectError(error.RuleFailed, requiredString(&t.ctx, sample, "pair"));
    try std.testing.expectEqualStrings("attribute 'pair' must be a string", t.ctx.message);
}

test "requiredString tells an absent attribute from one of the wrong type" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const sample = try t.withAttrs(.{}, &.{
        .{ "num", testing.num("3") },
        .{ "nul", .null },
        .{ "flag", .{ .bool = false } },
    });
    try std.testing.expectError(error.RuleFailed, requiredString(&t.ctx, sample, "missing"));
    try std.testing.expectEqualStrings("missing required string attribute 'missing'", t.ctx.message);
    try std.testing.expectError(error.RuleFailed, requiredString(&t.ctx, sample, "num"));
    try std.testing.expectEqualStrings("attribute 'num' must be a string", t.ctx.message);
    try std.testing.expectError(error.RuleFailed, requiredString(&t.ctx, sample, "nul"));
    try std.testing.expectEqualStrings("attribute 'nul' must be a string", t.ctx.message);
    try std.testing.expectError(error.RuleFailed, requiredString(&t.ctx, sample, "flag"));
    try std.testing.expectEqualStrings("attribute 'flag' must be a string", t.ctx.message);
}

test "stringList accepts a string or a list of strings and names the attribute when it fails" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const sample = try t.withAttrs(.{}, &.{
        .{ "s", testing.str("one") },
        .{ "pair", try t.strs(&.{ "a", "b" }) },
        .{ "empty", try t.strs(&.{}) },
        .{ "mixed", try t.array(&.{ testing.str("a"), testing.num("1") }) },
        .{ "flag", .{ .bool = true } },
    });
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"one"}), try stringList(&t.ctx, sample, "s"));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "a", "b" }), try stringList(&t.ctx, sample, "pair"));
    try std.testing.expectEqual(@as(usize, 0), (try stringList(&t.ctx, sample, "empty")).len);
    try std.testing.expectEqual(@as(usize, 0), (try optionalStringList(&t.ctx, sample, "missing")).len);
    try std.testing.expectError(error.RuleFailed, stringList(&t.ctx, sample, "mixed"));
    try std.testing.expectEqualStrings("attribute 'mixed' must be a string or a list of strings", t.ctx.message);
    try std.testing.expectError(error.RuleFailed, optionalStringList(&t.ctx, sample, "flag"));
    try std.testing.expectEqualStrings("attribute 'flag' must be a string or a list of strings", t.ctx.message);
    try std.testing.expectError(error.RuleFailed, stringList(&t.ctx, sample, "missing"));
    try std.testing.expectEqualStrings("missing required attribute 'missing'", t.ctx.message);
}

test "boolOr, reject, checkMoved and alwaysChecks" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const sample = try t.withAttrs(.{}, &.{ .{ "flag", .{ .bool = true } }, .{ "s", testing.str("x") } });
    try std.testing.expect(try boolOr(&t.ctx, sample, "flag", false));
    try std.testing.expect(try boolOr(&t.ctx, sample, "missing", true));
    try std.testing.expectError(error.RuleFailed, boolOr(&t.ctx, sample, "s", false));
    try std.testing.expectEqualStrings("attribute 's' must be a boolean", t.ctx.message);
    try reject(&t.ctx, sample, "missing", "set");
    try std.testing.expectError(error.RuleFailed, reject(&t.ctx, sample, "s", "set"));
    try std.testing.expectEqualStrings("set", t.ctx.message);
    const checked = try t.withAttrs(.{}, &.{.{ "check", .{ .bool = false } }});
    try std.testing.expectError(error.RuleFailed, checkMoved(&t.ctx, checked, "zig_fmt_check"));
    try std.testing.expectEqualStrings("attribute 'check' is gone: use the `zig_fmt_check` rule for the check", t.ctx.message);
    try std.testing.expectError(error.RuleFailed, alwaysChecks(&t.ctx, checked, "zig_fmt_check"));
    try std.testing.expectEqualStrings("`zig_fmt_check` always checks; remove `check`", t.ctx.message);
    try alwaysChecks(&t.ctx, sample, "zig_fmt_check");
}
