const std = @import("std");
const Allocator = std.mem.Allocator;
const sdk = @import("sindri_plugin");
pub const scan = @import("scan.zig");
pub const resolve = @import("resolve.zig");
pub const bun_lock = @import("bun_lock.zig");
pub const store = @import("store.zig");
pub const affected = @import("affected.zig");

pub const protocol_version = sdk.sync.protocol_version;

pub fn plugin(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    return sdk.reply.handshake(a, input, .{ .sync = protocol_version, .store = store.protocol_version, .affected = affected.protocol_version });
}

const Request = struct {
    protocol: i64,
    request: []const u8,
    files: []const resolve.File = &.{},
    skip: []const sdk.sync.Skip = &.{},
};

pub fn respond(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    const request = std.json.parseFromSliceLeaky(Request, a, input, .{ .ignore_unknown_fields = true }) catch
        return sdk.sync.failure(a, "malformed request");
    if (request.protocol != protocol_version)
        return sdk.sync.failure(a, try std.fmt.allocPrint(a, "unsupported sync protocol {d}", .{request.protocol}));
    if (std.mem.eql(u8, request.request, "declare")) return sdk.sync.declare(a, resolve.declaration);
    if (!std.mem.eql(u8, request.request, "resolve")) return sdk.sync.failure(a, "unknown request");

    var message: []const u8 = "";
    const packages = resolve.resolve(a, request.files, .{ .list = request.skip }, &message) catch |err| switch (err) {
        error.InvalidInput => return sdk.sync.failure(a, message),
        error.OutOfMemory => return error.OutOfMemory,
    };
    return sdk.sync.packages(a, packages);
}

test {
    _ = scan;
    _ = resolve;
    _ = @import("resolve_test.zig");
    _ = @import("bun_lock_test.zig");
    _ = @import("store_test.zig");
    _ = @import("affected_test.zig");
    _ = @import("path.zig");
}
