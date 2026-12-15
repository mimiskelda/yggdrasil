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

pub fn resolve(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    return sdk.sync.respond(a, input, sync.File, sync.declaration, resolveInput);
}

fn resolveInput(a: Allocator, input: sdk.sync.Input(sync.File), message: *[]const u8) sdk.sync.Error![]const sdk.sync.Target {
    return sync.resolve(a, input.files, input.paths, input.skips, message);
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
