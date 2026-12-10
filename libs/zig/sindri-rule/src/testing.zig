const std = @import("std");
const root = @import("root.zig");
const Value = std.json.Value;

pub fn str(s: []const u8) Value {
    return .{ .string = s };
}

pub fn num(text: []const u8) Value {
    return .{ .number_string = text };
}

pub const bun_workspace: root.Dep = .{ .label = "//:bun-workspace", .providers = &.{.{ .name = "BunWorkspaceInfo", .fields = &.{.{ .key = "store", .value = .{ .string = "//:bun-workspace" } }} }} };

pub const Fixture = struct {
    state: *std.heap.ArenaAllocator,
    ctx: root.Context,

    pub fn init() Fixture {
        const state = std.testing.allocator.create(std.heap.ArenaAllocator) catch @panic("out of memory");
        state.* = .init(std.testing.allocator);
        return .{ .state = state, .ctx = .{ .arena = state.allocator() } };
    }

    pub fn deinit(self: *Fixture) void {
        self.state.deinit();
        std.testing.allocator.destroy(self.state);
    }

    pub fn array(self: *Fixture, items: []const Value) !Value {
        var list = std.json.Array.init(self.ctx.arena);
        try list.appendSlice(items);
        return .{ .array = list };
    }

    pub fn strs(self: *Fixture, items: []const []const u8) !Value {
        var list = std.json.Array.init(self.ctx.arena);
        for (items) |s| try list.append(str(s));
        return .{ .array = list };
    }

    pub fn withAttrs(self: *Fixture, input: root.Input, attrs: []const struct { []const u8, Value }) !root.Input {
        const entries = try self.ctx.arena.alloc(root.AttrEntry, attrs.len);
        for (attrs, entries) |a, *e| e.* = .{ .key = a[0], .value = a[1] };
        var out = input;
        out.attrs = entries;
        return out;
    }

    pub fn run(self: *Fixture, comptime R: type, input: root.Input) root.Error!root.Output {
        self.ctx.message = "";
        return R.rule(&self.ctx, input);
    }

    pub fn expectFailure(self: *Fixture, comptime R: type, input: root.Input, message: []const u8) !void {
        try std.testing.expectError(error.RuleFailed, self.run(R, input));
        try std.testing.expectEqualStrings(message, self.ctx.message);
    }

    pub fn encode(self: *Fixture, out: root.Output) ![]const u8 {
        return root.json.encodeOutput(self.ctx.arena, out);
    }
};
