const std = @import("std");
const Allocator = std.mem.Allocator;

pub const protocol_version = 1;

pub fn json(a: Allocator, value: anytype) Allocator.Error![]const u8 {
    return jsonOptions(a, value, .{});
}

pub fn jsonOptions(a: Allocator, value: anytype, options: std.json.Stringify.Options) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer, .options = options };
    jws.write(value) catch return error.OutOfMemory;
    return out.written();
}

pub fn handshake(a: Allocator, input: []const u8, capabilities: anytype) Allocator.Error![]const u8 {
    const request = std.json.parseFromSliceLeaky(struct { protocol: i64, request: []const u8 }, a, input, .{ .ignore_unknown_fields = true }) catch
        return json(a, .{ .protocol = protocol_version, .@"error" = "malformed plugin request" });
    if (request.protocol != protocol_version) return json(a, .{ .protocol = protocol_version, .@"error" = "unsupported protocol" });
    if (!std.mem.eql(u8, request.request, "plugin")) return json(a, .{ .protocol = protocol_version, .@"error" = "unknown request" });
    return json(a, .{ .protocol = protocol_version, .capabilities = capabilities });
}
