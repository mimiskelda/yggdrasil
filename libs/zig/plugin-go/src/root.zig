const std = @import("std");
const Allocator = std.mem.Allocator;
pub const go_sum = @import("go_sum.zig");
pub const module_path = @import("module_path.zig");
pub const store = @import("store.zig");

pub const protocol_version = 1;

pub fn plugin(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    const request = std.json.parseFromSliceLeaky(struct { protocol: i64, request: []const u8 }, a, input, .{ .ignore_unknown_fields = true }) catch
        return reply(a, .{ .protocol = protocol_version, .@"error" = "malformed plugin request" });
    if (request.protocol != protocol_version) return reply(a, .{ .protocol = protocol_version, .@"error" = "unsupported protocol" });
    if (!std.mem.eql(u8, request.request, "plugin")) return reply(a, .{ .protocol = protocol_version, .@"error" = "unknown request" });
    return reply(a, .{ .protocol = protocol_version, .capabilities = .{ .store = store.protocol_version } });
}

fn reply(a: Allocator, value: anytype) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    jws.write(value) catch return error.OutOfMemory;
    return out.written();
}

test {
    _ = @import("root_test.zig");
    _ = @import("go_sum_test.zig");
    _ = @import("module_path_test.zig");
    _ = @import("store_test.zig");
}
