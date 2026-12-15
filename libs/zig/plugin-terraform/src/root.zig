const std = @import("std");
const Allocator = std.mem.Allocator;
const sdk = @import("sindri_plugin");
pub const hcl = @import("hcl.zig");
pub const resolve = @import("resolve.zig");
pub const lock = @import("lock.zig");
pub const store = @import("store.zig");

pub const protocol_version = sdk.sync.protocol_version;

pub fn plugin(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    return sdk.reply.handshake(a, input, .{ .sync = protocol_version, .store = store.protocol_version });
}

pub fn respond(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    return sdk.sync.respond(a, input, resolve.File, resolve.declaration, resolveInput);
}

fn resolveInput(a: Allocator, input: sdk.sync.Input(resolve.File), message: *[]const u8) sdk.sync.Error![]const sdk.sync.Target {
    return resolve.resolve(a, input.files, input.skips, message);
}

test {
    _ = hcl;
    _ = resolve;
    _ = @import("hcl_test.zig");
    _ = @import("resolve_test.zig");
    _ = @import("lock_test.zig");
    _ = @import("store_test.zig");
}
