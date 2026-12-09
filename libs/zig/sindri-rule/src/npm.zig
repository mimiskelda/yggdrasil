const std = @import("std");
const root = @import("root.zig");
const target = @import("target.zig");
const Context = root.Context;
const Error = root.Error;
const Input = root.Input;
const Output = root.Output;
const Provider = root.Provider;

pub const provider_name = "NpmPackageInfo";

pub const PackageInfo = struct {
    tarball: []const u8,
    package_name: []const u8,
    policy: []const u8,
    publish_files: u64,
};

pub fn provider(ctx: *Context, info: PackageInfo) Error!Provider {
    return .{ .name = provider_name, .fields = try ctx.list(root.ProviderField, &.{
        .{ .key = "tarball", .value = .{ .string = info.tarball } },
        .{ .key = "package_name", .value = .{ .string = info.package_name } },
        .{ .key = "policy", .value = .{ .string = info.policy } },
        .{ .key = "publish_files", .value = .{ .depset = info.publish_files } },
    }) };
}

pub fn addProvider(ctx: *Context, out: Output, info: PackageInfo) Error!Output {
    var result = out;
    result.providers = try ctx.concat(Provider, &.{ out.providers, &.{try provider(ctx, info)} });
    return result;
}

pub fn fromDeps(ctx: *Context, input: Input) Error!PackageInfo {
    const infos = try target.depProviders(ctx, PackageInfo, input, provider_name, decodeInfo);
    return switch (infos.len) {
        1 => infos[0],
        0 => ctx.fail("deps must include an npm_package target (it provides {s})", .{provider_name}),
        else => ctx.fail("deps must include exactly one npm_package target, found {d}", .{infos.len}),
    };
}

fn decodeInfo(p: Provider) ?PackageInfo {
    const tarball = target.providerField(p, "tarball") orelse return null;
    const package_name = target.providerField(p, "package_name") orelse return null;
    const policy = target.providerField(p, "policy") orelse return null;
    const publish_files = target.providerField(p, "publish_files") orelse return null;
    if (tarball != .string or package_name != .string or policy != .string or publish_files != .depset) return null;
    return .{ .tarball = tarball.string, .package_name = package_name.string, .policy = policy.string, .publish_files = publish_files.depset };
}

const testing = @import("testing.zig");

const sample_info: PackageInfo = .{ .tarball = "dist/libs/ts/result/mimiskelda-result.tgz", .package_name = "@mimiskelda/result", .policy = "policy/npm.ts", .publish_files = 1 };

fn defaultInfo(comptime id: u64) Provider {
    return comptime .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = id } }} };
}

fn packaged(comptime label: []const u8) root.Dep {
    return comptime .{ .label = label, .providers = &.{ defaultInfo(1), .{ .name = provider_name, .fields = &.{
        .{ .key = "tarball", .value = .{ .string = sample_info.tarball } },
        .{ .key = "package_name", .value = .{ .string = sample_info.package_name } },
        .{ .key = "policy", .value = .{ .string = sample_info.policy } },
        .{ .key = "publish_files", .value = .{ .depset = sample_info.publish_files } },
    } } } };
}

fn withDeps(deps: []const root.Dep) Input {
    return .{ .deps = deps };
}

test "fromDeps finds the one npm package the deps provide" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const library: root.Dep = .{ .label = "//a:lib", .providers = &.{defaultInfo(2)} };
    const malformed: root.Dep = .{ .label = "//a:bad", .providers = &.{.{ .name = "NpmPackageInfo", .fields = &.{.{ .key = "tarball", .value = .{ .string = "x.tgz" } }} }} };
    try std.testing.expectEqualDeep(sample_info, try fromDeps(ctx, withDeps(&.{ library, packaged("//a:package") })));
    try std.testing.expectError(error.RuleFailed, fromDeps(ctx, withDeps(&.{library})));
    try std.testing.expectEqualStrings("deps must include an npm_package target (it provides NpmPackageInfo)", ctx.message);
    try std.testing.expectError(error.RuleFailed, fromDeps(ctx, withDeps(&.{ packaged("//a:package"), packaged("//b:package") })));
    try std.testing.expectEqualStrings("deps must include exactly one npm_package target, found 2", ctx.message);
    try std.testing.expectError(error.RuleFailed, fromDeps(ctx, withDeps(&.{malformed})));
    try std.testing.expectEqualStrings("dep //a:bad has a malformed NpmPackageInfo provider", ctx.message);
}

test "addProvider appends the package's provider and round-trips through fromDeps" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try addProvider(ctx, .{ .providers = &.{defaultInfo(0)} }, sample_info);
    try std.testing.expectEqual(@as(usize, 2), out.providers.len);
    try std.testing.expectEqualDeep(sample_info, try fromDeps(ctx, withDeps(&.{.{ .label = "//a:package", .providers = out.providers }})));
}
