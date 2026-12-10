const std = @import("std");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const digest_mod = @import("../cas/digest.zig");
const le_codec = @import("../cas/le_codec.zig");
const path_mod = @import("../loader/path.zig");
const ir = @import("ir.zig");

const Digest = digest_mod.Digest;
const Action = ir.Action;
pub const ActionDigest = Digest;

const action_digest_domain = "sindri-action-v1\x00";

pub fn computeActionDigest(
    allocator: Allocator,
    action: Action,
    input_root_digest: Digest,
) Allocator.Error!ActionDigest {
    return computeActionDigestWithToolchains(allocator, action, input_root_digest, &.{});
}

pub fn computeActionDigestWithToolchains(
    allocator: Allocator,
    action: Action,
    input_root_digest: Digest,
    mount_digests: []const [32]u8,
) Allocator.Error!ActionDigest {
    std.debug.assert(mount_digests.len == action.toolchains.len + action.stores.len);
    const toolchain_digests = mount_digests[0..action.toolchains.len];
    const store_digests = mount_digests[action.toolchains.len..];
    const sorted_env = try sortedView(ir.EnvVar, allocator, action.env, envLessThan);
    defer freeView(ir.EnvVar, allocator, sorted_env, action.env);
    const sorted_outputs = try sortedView([]const u8, allocator, action.outputs, path_mod.lessThanStr);
    defer freeView([]const u8, allocator, sorted_outputs, action.outputs);
    const sorted_props = try sortedView(ir.Property, allocator, action.platform_properties, propertyLessThan);
    defer freeView(ir.Property, allocator, sorted_props, action.platform_properties);

    var hasher = Sha256.init(.{});
    var total_bytes: u64 = 0;

    hashUpdate(&hasher, &total_bytes, action_digest_domain);

    hashUpdateU32(&hasher, &total_bytes, @intCast(action.argv.len));
    for (action.argv) |arg| {
        hashUpdateBytes(&hasher, &total_bytes, arg);
    }

    hashUpdateU32(&hasher, &total_bytes, @intCast(sorted_env.len));
    for (sorted_env) |e| {
        hashUpdateBytes(&hasher, &total_bytes, e.key);
        hashUpdateBytes(&hasher, &total_bytes, e.value);
    }

    hashUpdate(&hasher, &total_bytes, &input_root_digest.hash);
    hashUpdateU64(&hasher, &total_bytes, input_root_digest.size_bytes);

    hashUpdateU32(&hasher, &total_bytes, @intCast(sorted_outputs.len));
    for (sorted_outputs) |out_path| {
        hashUpdateBytes(&hasher, &total_bytes, out_path);
    }

    hashUpdateU32(&hasher, &total_bytes, @intCast(sorted_props.len));
    for (sorted_props) |p| {
        hashUpdateBytes(&hasher, &total_bytes, p.key);
        hashUpdateBytes(&hasher, &total_bytes, p.value);
    }

    if (action.toolchains.len > 0) {
        hashUpdate(&hasher, &total_bytes, "toolchains\x00");
        hashUpdateU32(&hasher, &total_bytes, @intCast(action.toolchains.len));
        for (action.toolchains, toolchain_digests) |name, d| {
            hashUpdateBytes(&hasher, &total_bytes, name);
            hashUpdate(&hasher, &total_bytes, &d);
        }
    }

    if (action.stores.len > 0) {
        hashUpdate(&hasher, &total_bytes, "stores\x00");
        hashUpdateU32(&hasher, &total_bytes, @intCast(action.stores.len));
        for (action.stores, store_digests) |req, d| {
            hashUpdateBytes(&hasher, &total_bytes, req.role);
            hashUpdate(&hasher, &total_bytes, &d);
        }
    }

    var hash: [32]u8 = undefined;
    hasher.final(&hash);
    return .{
        .hash = hash,
        .size_bytes = total_bytes,
    };
}

fn envLessThan(_: void, a: ir.EnvVar, b: ir.EnvVar) bool {
    return std.mem.order(u8, a.key, b.key) == .lt;
}

fn propertyLessThan(_: void, a: ir.Property, b: ir.Property) bool {
    return std.mem.order(u8, a.key, b.key) == .lt;
}

fn sortedView(
    comptime T: type,
    allocator: Allocator,
    items: []const T,
    comptime lessThan: fn (void, T, T) bool,
) Allocator.Error![]const T {
    if (std.sort.isSorted(T, items, {}, lessThan)) return items;
    const copy = try allocator.dupe(T, items);
    std.mem.sort(T, copy, {}, lessThan);
    return copy;
}

fn freeView(comptime T: type, allocator: Allocator, view: []const T, items: []const T) void {
    if (view.ptr != items.ptr) allocator.free(view);
}

fn hashUpdate(hasher: *Sha256, total: *u64, bytes: []const u8) void {
    hasher.update(bytes);
    total.* += bytes.len;
}

fn hashUpdateU32(hasher: *Sha256, total: *u64, v: u32) void {
    hashUpdate(hasher, total, &le_codec.intBytes(u32, v));
}

fn hashUpdateU64(hasher: *Sha256, total: *u64, v: u64) void {
    hashUpdate(hasher, total, &le_codec.intBytes(u64, v));
}

fn hashUpdateBytes(hasher: *Sha256, total: *u64, bytes: []const u8) void {
    hashUpdateU32(hasher, total, @intCast(bytes.len));
    hashUpdate(hasher, total, bytes);
}

test "computeActionDigestWithToolchains keys on toolchain names, digests and order" {
    const gpa = std.testing.allocator;
    const root = Digest.fromBytes("tree");
    const plain: Action = .{ .argv = &.{"bun"}, .env = &.{}, .input_depset = 0, .outputs = &.{"o"}, .platform_properties = &.{} };
    var with = plain;
    with.toolchains = &.{ "bun", "zig" };
    var swapped = plain;
    swapped.toolchains = &.{ "zig", "bun" };
    const bun_a: [32]u8 = @splat(1);
    const bun_b: [32]u8 = @splat(2);
    const zig: [32]u8 = @splat(3);

    const base = try computeActionDigest(gpa, plain, root);
    try std.testing.expect(base.eql(try computeActionDigestWithToolchains(gpa, plain, root, &.{})));
    const k1 = try computeActionDigestWithToolchains(gpa, with, root, &.{ bun_a, zig });
    try std.testing.expect(!k1.eql(base));
    try std.testing.expect(k1.eql(try computeActionDigestWithToolchains(gpa, with, root, &.{ bun_a, zig })));
    try std.testing.expect(!k1.eql(try computeActionDigestWithToolchains(gpa, with, root, &.{ bun_b, zig })));
    try std.testing.expect(!k1.eql(try computeActionDigestWithToolchains(gpa, swapped, root, &.{ zig, bun_a })));
}

test "an action's store requests key on role, store key and order, never on the defining label" {
    const gpa = std.testing.allocator;
    const root = Digest.fromBytes("tree");
    const plain: Action = .{ .argv = &.{"go"}, .env = &.{}, .input_depset = 0, .outputs = &.{"o"}, .platform_properties = &.{}, .toolchains = &.{"go"} };
    var one = plain;
    one.stores = &.{.{ .role = "go_modules", .label = "//:go-workspace" }};
    var relabelled = plain;
    relabelled.stores = &.{.{ .role = "go_modules", .label = "//other:store" }};
    var renamed = plain;
    renamed.stores = &.{.{ .role = "modules", .label = "//:go-workspace" }};
    var two = plain;
    two.stores = &.{ .{ .role = "a", .label = "//:a" }, .{ .role = "b", .label = "//:b" } };
    var two_swapped = plain;
    two_swapped.stores = &.{ .{ .role = "b", .label = "//:b" }, .{ .role = "a", .label = "//:a" } };
    const go: [32]u8 = @splat(1);
    const store_a: [32]u8 = @splat(2);
    const store_b: [32]u8 = @splat(3);

    const base = try computeActionDigestWithToolchains(gpa, plain, root, &.{go});
    const k1 = try computeActionDigestWithToolchains(gpa, one, root, &.{ go, store_a });
    try std.testing.expect(!k1.eql(base));
    try std.testing.expect(k1.eql(try computeActionDigestWithToolchains(gpa, relabelled, root, &.{ go, store_a })));
    try std.testing.expect(!k1.eql(try computeActionDigestWithToolchains(gpa, one, root, &.{ go, store_b })));
    try std.testing.expect(!k1.eql(try computeActionDigestWithToolchains(gpa, renamed, root, &.{ go, store_a })));
    const k2 = try computeActionDigestWithToolchains(gpa, two, root, &.{ go, store_a, store_b });
    try std.testing.expect(!k2.eql(try computeActionDigestWithToolchains(gpa, two_swapped, root, &.{ go, store_b, store_a })));
}

test "the execution constraint is not part of the action key" {
    const gpa = std.testing.allocator;
    const root = Digest.fromBytes("tree");
    const anywhere: Action = .{ .argv = &.{"zig"}, .env = &.{}, .input_depset = 0, .outputs = &.{"o"}, .platform_properties = &.{}, .toolchains = &.{"zig"} };
    var native = anywhere;
    native.exec = .target;
    const tc: [32]u8 = @splat(7);
    try std.testing.expect((try computeActionDigestWithToolchains(gpa, anywhere, root, &.{tc})).eql(
        try computeActionDigestWithToolchains(gpa, native, root, &.{tc}),
    ));
}

test "computeActionDigest is deterministic and sensitive to all fields" {
    const gpa = std.testing.allocator;
    const root_a = Digest.fromBytes("tree-a");
    const root_b = Digest.fromBytes("tree-b");

    const base: Action = .{
        .argv = &.{ "/bin/sh", "-c", "cat a > out" },
        .env = &.{
            .{ .key = "Z", .value = "1" },
            .{ .key = "A", .value = "2" },
        },
        .input_depset = 0,
        .outputs = &.{ "b.out", "a.out" },
        .platform_properties = &.{
            .{ .key = "os", .value = "linux" },
            .{ .key = "arch", .value = "x86_64" },
        },
    };
    const reordered: Action = .{
        .argv = &.{ "/bin/sh", "-c", "cat a > out" },
        .env = &.{
            .{ .key = "A", .value = "2" },
            .{ .key = "Z", .value = "1" },
        },
        .input_depset = 99,
        .outputs = &.{ "a.out", "b.out" },
        .platform_properties = &.{
            .{ .key = "arch", .value = "x86_64" },
            .{ .key = "os", .value = "linux" },
        },
    };

    const d1 = try computeActionDigest(gpa, base, root_a);
    const d2 = try computeActionDigest(gpa, reordered, root_a);
    try std.testing.expect(d1.eql(d2));

    const d_diff_input = try computeActionDigest(gpa, base, root_b);
    try std.testing.expect(!d1.eql(d_diff_input));

    var diff_argv = base;
    diff_argv.argv = &.{ "/bin/sh", "-c", "cat b > out" };
    try std.testing.expect(!d1.eql(try computeActionDigest(gpa, diff_argv, root_a)));

    var diff_env = base;
    diff_env.env = &.{
        .{ .key = "A", .value = "3" },
        .{ .key = "Z", .value = "1" },
    };
    try std.testing.expect(!d1.eql(try computeActionDigest(gpa, diff_env, root_a)));

    var diff_prop = base;
    diff_prop.platform_properties = &.{
        .{ .key = "os", .value = "macos" },
        .{ .key = "arch", .value = "x86_64" },
    };
    try std.testing.expect(!d1.eql(try computeActionDigest(gpa, diff_prop, root_a)));
}

test "computeActionDigest allocates only for fields that are not already sorted" {
    var no_memory = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const sorted: Action = .{
        .argv = &.{"true"},
        .env = &.{ .{ .key = "A", .value = "1" }, .{ .key = "Z", .value = "2" } },
        .input_depset = 0,
        .outputs = &.{ "a.out", "b.out" },
        .platform_properties = &.{ .{ .key = "arch", .value = "x86_64" }, .{ .key = "os", .value = "linux" } },
    };
    const d = try computeActionDigest(no_memory.allocator(), sorted, Digest.empty);

    var unsorted = sorted;
    unsorted.env = &.{ .{ .key = "Z", .value = "2" }, .{ .key = "A", .value = "1" } };
    try std.testing.expectError(error.OutOfMemory, computeActionDigest(no_memory.allocator(), unsorted, Digest.empty));
    try std.testing.expect(d.eql(try computeActionDigest(std.testing.allocator, unsorted, Digest.empty)));
}
