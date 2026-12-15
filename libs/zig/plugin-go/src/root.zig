const std = @import("std");
const Allocator = std.mem.Allocator;
const sdk = @import("sindri_plugin");
pub const go_sum = @import("go_sum.zig");
pub const go_mod = @import("go_mod.zig");
pub const go_work = @import("go_work.zig");
pub const go_source = @import("go_source.zig");
pub const go_root = @import("go_root.zig");
pub const semver = @import("semver.zig");
pub const module_path = @import("module_path.zig");
pub const store = @import("store.zig");
pub const sync = @import("sync.zig");
pub const embed = @import("embed.zig");
pub const affected = @import("affected.zig");

pub const protocol_version = sdk.sync.protocol_version;

pub fn plugin(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    return sdk.reply.handshake(a, input, .{ .sync = protocol_version, .store = store.protocol_version, .affected = affected.protocol_version });
}

const ResolveRequest = struct {
    protocol: i64,
    request: []const u8,
    files: []const sync.File = &.{},
    paths: ?[]const []const u8 = null,
    skip: []const sdk.sync.Skip = &.{},
};

pub fn resolve(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    const request = std.json.parseFromSliceLeaky(ResolveRequest, a, input, .{ .ignore_unknown_fields = true }) catch
        return sdk.sync.failure(a, "malformed resolve request");
    if (request.protocol != protocol_version)
        return sdk.sync.failure(a, try std.fmt.allocPrint(a, "unsupported sync protocol {d}", .{request.protocol}));
    if (std.mem.eql(u8, request.request, "declare")) return sdk.sync.declare(a, sync.declaration);
    if (!std.mem.eql(u8, request.request, "resolve")) return sdk.sync.failure(a, "unknown request");

    var message: []const u8 = "";
    const targets = sync.resolve(a, request.files, request.paths, .{ .list = request.skip }, &message) catch |err| switch (err) {
        error.InvalidInput => return sdk.sync.failure(a, message),
        error.OutOfMemory => return error.OutOfMemory,
    };
    return sdk.sync.packages(a, targets);
}

test {
    _ = @import("root_test.zig");
    _ = @import("go_sum_test.zig");
    _ = @import("module_path_test.zig");
    _ = @import("store_test.zig");
    _ = @import("go_mod_test.zig");
    _ = @import("go_source_test.zig");
    _ = @import("sync_test.zig");
    _ = @import("affected_test.zig");
    _ = @import("semver_test.zig");
}
