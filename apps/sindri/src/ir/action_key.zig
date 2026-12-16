const std = @import("std");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const digest_mod = @import("../cas/digest.zig");
const le_codec = @import("../cas/le_codec.zig");
const path_mod = @import("../loader/path.zig");
const ir = @import("ir.zig");
const workspace_mod = @import("../loader/workspace.zig");

const Digest = digest_mod.Digest;
const Action = ir.Action;
pub const ActionDigest = Digest;

const action_digest_domain = "sindri-action-v1\x00";
const local_key_domain = "sindri-local-action-v1\x00";

pub const Platform = struct {
    os: []const u8,
    arch: []const u8,
};

pub fn keysOnPlatform(action: Action) bool {
    if (action.stores.len > 0) return true;
    for (action.toolchains) |name| {
        if (!std.mem.eql(u8, name, workspace_mod.rule_scripts_mount)) return true;
    }
    return false;
}

pub fn localActionKey(action: Action, action_digest: ActionDigest, execution_platform: ?Platform) ActionDigest {
    if (keysOnPlatform(action)) return action_digest;
    var hasher = Sha256.init(.{});
    var total_bytes: u64 = 0;
    hashUpdate(&hasher, &total_bytes, local_key_domain);
    if (execution_platform) |p| {
        hashUpdate(&hasher, &total_bytes, "\x01");
        hashUpdateBytes(&hasher, &total_bytes, p.os);
        hashUpdateBytes(&hasher, &total_bytes, p.arch);
    } else {
        hashUpdate(&hasher, &total_bytes, "\x00");
    }
    hashUpdate(&hasher, &total_bytes, &action_digest.hash);
    hashUpdateU64(&hasher, &total_bytes, action_digest.size_bytes);
    var hash: [32]u8 = undefined;
    hasher.final(&hash);
    return .{ .hash = hash, .size_bytes = total_bytes };
}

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

test "a local key of an action without a platform-bound mount names its execution platform" {
    const gpa = std.testing.allocator;
    const root = Digest.fromBytes("tree");
    const genrule: Action = .{ .argv = &.{ "/bin/sh", "-c", "uname > o" }, .env = &.{}, .input_depset = 0, .outputs = &.{"o"}, .platform_properties = &.{} };
    var scripts_only = genrule;
    scripts_only.toolchains = &.{"rule_scripts"};
    const linux: Platform = .{ .os = "linux", .arch = "x86_64" };
    const linux_arm: Platform = .{ .os = "linux", .arch = "aarch64" };
    const mac: Platform = .{ .os = "macos", .arch = "aarch64" };

    const d = try computeActionDigest(gpa, genrule, root);
    try std.testing.expectEqualStrings("9f908e7bfae63ebf775b56e1ce4882e0fa5b86392595b551d0a693ba3e053669", &d.toHex());
    const on_linux = localActionKey(genrule, d, linux);
    try std.testing.expectEqualStrings("55037a4522f711848a45f83c0988329b166cf68e54a51ead14d08bb289eb5fbf", &on_linux.toHex());
    try std.testing.expect(on_linux.eql(localActionKey(genrule, d, .{ .os = "linux", .arch = "x86_64" })));
    try std.testing.expect(!on_linux.eql(d));
    try std.testing.expect(!on_linux.eql(localActionKey(genrule, d, linux_arm)));
    try std.testing.expect(!on_linux.eql(localActionKey(genrule, d, mac)));
    try std.testing.expect(!on_linux.eql(localActionKey(genrule, d, null)));
    try std.testing.expect(!localActionKey(genrule, d, .{ .os = "linuxx", .arch = "86_64" }).eql(on_linux));

    const s = try computeActionDigestWithToolchains(gpa, scripts_only, root, &.{@as([32]u8, @splat(5))});
    try std.testing.expect(!localActionKey(scripts_only, s, linux).eql(localActionKey(scripts_only, s, mac)));
}

test "a local key of an action with a toolchain or a store is its action digest, unchanged on every platform" {
    const gpa = std.testing.allocator;
    const root = Digest.fromBytes("tree");
    const zig: Action = .{ .argv = &.{ "zig", "build" }, .env = &.{}, .input_depset = 0, .outputs = &.{"o"}, .platform_properties = &.{}, .toolchains = &.{ "zig", "rule_scripts" } };
    const go: Action = .{ .argv = &.{ "go", "build" }, .env = &.{}, .input_depset = 0, .outputs = &.{"o"}, .platform_properties = &.{}, .stores = &.{.{ .role = "go_modules", .label = "//:go-workspace" }} };
    const linux: Platform = .{ .os = "linux", .arch = "x86_64" };
    const mac: Platform = .{ .os = "macos", .arch = "aarch64" };

    const zd = try computeActionDigestWithToolchains(gpa, zig, root, &.{ @as([32]u8, @splat(1)), @as([32]u8, @splat(2)) });
    try std.testing.expectEqualStrings("016f30cbec9fc1ea75f2db6d631c8e432e61809b021b26d57ab8594f594bf2eb", &zd.toHex());
    const gd = try computeActionDigestWithToolchains(gpa, go, root, &.{@as([32]u8, @splat(3))});
    try std.testing.expectEqualStrings("6a467b1210dab66a712be57d6e06b75c2e3f871f67715e9651baf54b7c24fd85", &gd.toHex());
    for ([_]?Platform{ linux, mac, null }) |p| {
        try std.testing.expect(localActionKey(zig, zd, p).eql(zd));
        try std.testing.expect(localActionKey(go, gd, p).eql(gd));
    }
}
