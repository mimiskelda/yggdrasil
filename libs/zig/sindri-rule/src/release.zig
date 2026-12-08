const std = @import("std");
const root = @import("root.zig");
const target = @import("target.zig");
const Context = root.Context;
const Error = root.Error;
const Input = root.Input;
const Output = root.Output;
const Provider = root.Provider;

pub const provider_name = "ReleaseAssetInfo";

pub const AssetInfo = struct { path: []const u8, version_file: []const u8 };

pub fn provider(ctx: *Context, info: AssetInfo) Error!Provider {
    return .{ .name = provider_name, .fields = try ctx.list(root.ProviderField, &.{
        .{ .key = "path", .value = .{ .string = info.path } },
        .{ .key = "version_file", .value = .{ .string = info.version_file } },
    }) };
}

pub fn addProvider(ctx: *Context, out: Output, info: AssetInfo) Error!Output {
    var result = out;
    result.providers = try ctx.concat(Provider, &.{ out.providers, &.{try provider(ctx, info)} });
    return result;
}

pub fn fromDeps(ctx: *Context, input: Input) Error!AssetInfo {
    const infos = try target.depProviders(ctx, AssetInfo, input, provider_name, decodeInfo);
    return switch (infos.len) {
        1 => infos[0],
        0 => ctx.fail("deps must include a release_asset target (it provides {s})", .{provider_name}),
        else => ctx.fail("deps must include exactly one release_asset target, found {d}", .{infos.len}),
    };
}

fn decodeInfo(p: Provider) ?AssetInfo {
    const path = target.providerField(p, "path") orelse return null;
    const version_file = target.providerField(p, "version_file") orelse return null;
    if (path != .string or version_file != .string or path.string.len == 0) return null;
    return .{ .path = path.string, .version_file = version_file.string };
}

const testing = @import("testing.zig");

fn defaultInfo(comptime id: u64) Provider {
    return comptime .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = id } }} };
}

const regent: AssetInfo = .{ .path = "dist/release-assets/regent-linux-x64", .version_file = "dist/release-assets/regent-linux-x64.version" };

fn staged(comptime label: []const u8) root.Dep {
    return comptime .{ .label = label, .providers = &.{ defaultInfo(1), .{ .name = provider_name, .fields = &.{
        .{ .key = "path", .value = .{ .string = regent.path } },
        .{ .key = "version_file", .value = .{ .string = regent.version_file } },
    } } } };
}

test "fromDeps finds the one staged asset the deps provide" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const library: root.Dep = .{ .label = "//a:lib", .providers = &.{defaultInfo(2)} };
    const marker: root.Dep = .{ .label = "//a:old", .providers = &.{.{ .name = "ReleaseAssetInfo" }} };
    try std.testing.expectEqualDeep(regent, try fromDeps(ctx, .{ .deps = &.{ library, staged("//a:release-asset") } }));
    try std.testing.expectError(error.RuleFailed, fromDeps(ctx, .{ .deps = &.{library} }));
    try std.testing.expectEqualStrings("deps must include a release_asset target (it provides ReleaseAssetInfo)", ctx.message);
    try std.testing.expectError(error.RuleFailed, fromDeps(ctx, .{ .deps = &.{ staged("//a:one"), staged("//b:two") } }));
    try std.testing.expectEqualStrings("deps must include exactly one release_asset target, found 2", ctx.message);
    try std.testing.expectError(error.RuleFailed, fromDeps(ctx, .{ .deps = &.{marker} }));
    try std.testing.expectEqualStrings("dep //a:old has a malformed ReleaseAssetInfo provider", ctx.message);
}

test "addProvider appends the asset's provider, which fromDeps reads back" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try addProvider(ctx, .{ .providers = &.{defaultInfo(0)} }, regent);
    try std.testing.expectEqualDeep(staged("//x:y").providers[1], out.providers[1]);
    try std.testing.expectEqualDeep(regent, try fromDeps(ctx, .{ .deps = &.{.{ .label = "//x:y", .providers = out.providers }} }));
}
