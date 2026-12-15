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

pub fn respond(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    return sdk.sync.respond(a, input, resolve.File, resolve.declaration, resolveInput);
}

fn resolveInput(a: Allocator, input: sdk.sync.Input(resolve.File), message: *[]const u8) sdk.sync.Error![]const sdk.sync.Target {
    return resolve.resolve(a, input.files, input.skips, message);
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
