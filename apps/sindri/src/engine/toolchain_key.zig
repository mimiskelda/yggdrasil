const std = @import("std");
const workspace_mod = @import("../loader/workspace.zig");
const digest_mod = @import("../cas/digest.zig");

const Digest = digest_mod.Digest;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const mount_dir = "_toolchains";
pub const sandbox_mount_root = "/sindri/toolchains";
pub const store_dir = "toolchains";

const key_domain = "sindri-toolchain-v1\x00";
const key_domain_multi = "sindri-toolchain-multi-v1\x00";

pub const Platform = struct {
    os: []const u8,
    arch: []const u8,

    pub const host: Platform = .{ .os = @tagName(@import("builtin").os.tag), .arch = @tagName(@import("builtin").cpu.arch) };

    pub fn parse(s: []const u8) ?Platform {
        const dash = std.mem.findScalar(u8, s, '-') orelse return null;
        if (dash == 0 or dash + 1 == s.len) return null;
        return .{ .os = s[0..dash], .arch = s[dash + 1 ..] };
    }
};

pub fn keyDigest(spec: workspace_mod.ToolchainSpec, plat: workspace_mod.ToolchainPlatform) [32]u8 {
    var h = Sha256.init(.{});
    const parts = [_][]const u8{ spec.name, spec.version, plat.os, plat.arch };
    if (plat.archives.len == 1 and plat.archives[0].excludes.len == 0) {
        h.update(key_domain);
        for (parts) |p| hashStr(&h, p);
        hashStr(&h, plat.archives[0].sha256);
    } else {
        h.update(key_domain_multi);
        for (parts) |p| hashStr(&h, p);
        hashLen(&h, plat.archives.len);
        for (plat.archives) |ar| {
            hashStr(&h, ar.sha256);
            hashLen(&h, ar.excludes.len);
            for (ar.excludes) |g| hashStr(&h, g);
        }
    }
    var strip: [4]u8 = undefined;
    std.mem.writeInt(u32, &strip, spec.strip_components, .little);
    h.update(&strip);
    hashLen(&h, spec.paths.len);
    for (spec.paths) |p| hashStr(&h, p);
    return h.finalResult();
}

fn hashLen(h: *Sha256, n: usize) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, n, .little);
    h.update(&buf);
}

fn hashStr(h: *Sha256, s: []const u8) void {
    hashLen(h, s.len);
    h.update(s);
}

pub fn pluginStoreDigest(module_sha256: [32]u8, store_name: []const u8, lockfile_sha256: [32]u8, os: []const u8, arch: []const u8) [32]u8 {
    var h = Sha256.init(.{});
    h.update(plugin_store_key_domain);
    const parts = [_][]const u8{ &module_sha256, store_name, &lockfile_sha256, os, arch };
    for (parts) |p| hashStr(&h, p);
    return h.finalResult();
}

const plugin_store_key_domain = "sindri-plugin-store-v1\x00";
const plugin_store_lockfiles_domain = "sindri-plugin-store-lockfiles-v1\x00";

pub fn lockfilesDigest(paths: []const []const u8, sha256s: []const [32]u8) [32]u8 {
    std.debug.assert(paths.len == sha256s.len and paths.len > 0);
    if (paths.len == 1) return sha256s[0];
    var h = Sha256.init(.{});
    h.update(plugin_store_lockfiles_domain);
    for (paths, sha256s) |path, *sum| {
        hashStr(&h, path);
        hashStr(&h, sum);
    }
    return h.finalResult();
}

const target_store_key_domain = "sindri-target-store-v1\x00";

pub fn targetStoreDigest(module_sha256: [32]u8, lockfile_paths: []const []const u8, lockfile_sha256s: []const [32]u8, os: []const u8, arch: []const u8) [32]u8 {
    std.debug.assert(lockfile_paths.len == lockfile_sha256s.len and lockfile_paths.len > 0);
    var h = Sha256.init(.{});
    h.update(target_store_key_domain);
    hashStr(&h, &module_sha256);
    hashLen(&h, lockfile_paths.len);
    for (lockfile_paths, lockfile_sha256s) |path, *sum| {
        hashStr(&h, path);
        hashStr(&h, sum);
    }
    hashStr(&h, os);
    hashStr(&h, arch);
    return h.finalResult();
}

pub fn pluginModuleSha256(module: workspace_mod.PluginModule, file_sha256: ?[32]u8) ?[32]u8 {
    return switch (module) {
        .http => |pin| blk: {
            var out: [32]u8 = undefined;
            _ = std.fmt.hexToBytes(&out, pin.sha256) catch break :blk null;
            break :blk out;
        },
        .path, .label => file_sha256,
    };
}

const rule_scripts_key_domain = "sindri-rule-scripts-v1\x00";

pub fn ruleScriptsDigest(tree: Digest) [32]u8 {
    var h = Sha256.init(.{});
    h.update(rule_scripts_key_domain);
    h.update(&tree.hash);
    hashLen(&h, tree.size_bytes);
    return h.finalResult();
}

pub fn envVarName(buf: []u8, name: []const u8) ![]const u8 {
    const prefix = "SINDRI_TOOLCHAIN_";
    if (prefix.len + name.len > buf.len) return error.NameTooLong;
    @memcpy(buf[0..prefix.len], prefix);
    for (name, 0..) |c, i| buf[prefix.len + i] = std.ascii.toUpper(c);
    return buf[0 .. prefix.len + name.len];
}

const testing = std.testing;

pub const two_platforms =
    \\toolchain "bun" version="1.0.0" strip_components=1 {
    \\    path "bin"
    \\    platform os="linux" arch="x86_64" url="https://example.invalid/l.tgz" sha256="1111111111111111111111111111111111111111111111111111111111111111"
    \\    platform os="macos" arch="aarch64" url="https://example.invalid/m.tgz" sha256="2222222222222222222222222222222222222222222222222222222222222222"
    \\}
    \\toolchain "zig" version="0.17.1" {
    \\    platform os="linux" arch="x86_64" url="https://example.invalid/z.tar.xz" sha256="3333333333333333333333333333333333333333333333333333333333333333"
    \\}
;

test "toolchain digests differ per platform and change with every pinned field" {
    var ws = try workspace_mod.parse(testing.allocator, two_platforms);
    defer ws.deinit();
    const bun = ws.findToolchain("bun").?;
    const linux = keyDigest(bun, bun.platformFor("linux", "x86_64").?);
    const mac = keyDigest(bun, bun.platformFor("macos", "aarch64").?);
    try testing.expect(!std.mem.eql(u8, &linux, &mac));

    var bumped = bun;
    bumped.version = "1.0.1";
    try testing.expect(!std.mem.eql(u8, &linux, &keyDigest(bumped, bun.platformFor("linux", "x86_64").?)));
    var stripped = bun;
    stripped.strip_components = 0;
    try testing.expect(!std.mem.eql(u8, &linux, &keyDigest(stripped, bun.platformFor("linux", "x86_64").?)));
    var repathed = bun;
    repathed.paths = &.{"."};
    try testing.expect(!std.mem.eql(u8, &linux, &keyDigest(repathed, bun.platformFor("linux", "x86_64").?)));
    var mirrored = bun.platformFor("linux", "x86_64").?;
    mirrored.archives = &.{.{ .url = "https://mirror.invalid/l.tgz", .sha256 = mirrored.archives[0].sha256 }};
    try testing.expectEqualSlices(u8, &linux, &keyDigest(bun, mirrored));
}

test "multi-archive toolchain digests cover every archive sha256 and exclude, in order" {
    var ws = try workspace_mod.parse(testing.allocator,
        \\toolchain "rust" version="1" strip_components=2 {
        \\    platform os="linux" arch="x86_64" url="https://example.invalid/a.tar.xz" sha256="1111111111111111111111111111111111111111111111111111111111111111"
        \\    platform os="macos" arch="aarch64" {
        \\        archive url="https://example.invalid/a.tar.xz" sha256="1111111111111111111111111111111111111111111111111111111111111111"
        \\    }
        \\}
    );
    defer ws.deinit();
    const rust = ws.findToolchain("rust").?;
    const a = "1111111111111111111111111111111111111111111111111111111111111111";
    const b = "2222222222222222222222222222222222222222222222222222222222222222";
    const Archive = workspace_mod.ToolchainArchive;
    const plat = struct {
        fn of(archives: []const Archive) workspace_mod.ToolchainPlatform {
            return .{ .os = "linux", .arch = "x86_64", .archives = archives };
        }
    }.of;

    var mac_as_linux = rust.platformFor("macos", "aarch64").?;
    mac_as_linux.os = "linux";
    mac_as_linux.arch = "x86_64";
    const one = keyDigest(rust, rust.platformFor("linux", "x86_64").?);
    try testing.expectEqualSlices(u8, &one, &keyDigest(rust, mac_as_linux));

    const ab = keyDigest(rust, plat(&.{ .{ .url = "u", .sha256 = a }, .{ .url = "v", .sha256 = b } }));
    const digests = [_][32]u8{
        one,
        ab,
        keyDigest(rust, plat(&.{ .{ .url = "u", .sha256 = b }, .{ .url = "v", .sha256 = a } })),
        keyDigest(rust, plat(&.{ .{ .url = "u", .sha256 = a }, .{ .url = "v", .sha256 = a } })),
        keyDigest(rust, plat(&.{.{ .url = "u", .sha256 = a, .excludes = &.{"manifest.in"} }})),
        keyDigest(rust, plat(&.{ .{ .url = "u", .sha256 = a, .excludes = &.{"manifest.in"} }, .{ .url = "v", .sha256 = b } })),
        keyDigest(rust, plat(&.{ .{ .url = "u", .sha256 = a }, .{ .url = "v", .sha256 = b, .excludes = &.{"manifest.in"} } })),
        keyDigest(rust, plat(&.{ .{ .url = "u", .sha256 = a }, .{ .url = "v", .sha256 = b, .excludes = &.{"share/**"} } })),
    };
    for (digests, 0..) |x, i| for (digests[0..i]) |y| try testing.expect(!std.mem.eql(u8, &x, &y));
    try testing.expectEqualSlices(u8, &ab, &keyDigest(rust, plat(&.{ .{ .url = "m1", .sha256 = a }, .{ .url = "m2", .sha256 = b } })));
}

test "a target-defined store keys on the module, every lock file path and sha256 in order, and the platform" {
    const module_a: [32]u8 = @splat(1);
    const module_b: [32]u8 = @splat(2);
    const sum_a: [32]u8 = @splat(3);
    const sum_b: [32]u8 = @splat(4);
    const base = targetStoreDigest(module_a, &.{ "go.work.sum", "app/go.sum" }, &.{ sum_a, sum_b }, "linux", "x86_64");
    const variants = [_][32]u8{
        base,
        targetStoreDigest(module_b, &.{ "go.work.sum", "app/go.sum" }, &.{ sum_a, sum_b }, "linux", "x86_64"),
        targetStoreDigest(module_a, &.{ "app/go.sum", "go.work.sum" }, &.{ sum_b, sum_a }, "linux", "x86_64"),
        targetStoreDigest(module_a, &.{ "go.work.sum", "lib/go.sum" }, &.{ sum_a, sum_b }, "linux", "x86_64"),
        targetStoreDigest(module_a, &.{ "go.work.sum", "app/go.sum" }, &.{ sum_a, sum_a }, "linux", "x86_64"),
        targetStoreDigest(module_a, &.{"go.work.sum"}, &.{sum_a}, "linux", "x86_64"),
        targetStoreDigest(module_a, &.{ "go.work.sum", "app/go.sum" }, &.{ sum_a, sum_b }, "macos", "x86_64"),
        targetStoreDigest(module_a, &.{ "go.work.sum", "app/go.sum" }, &.{ sum_a, sum_b }, "linux", "aarch64"),
        pluginStoreDigest(module_a, "go_modules", sum_a, "linux", "x86_64"),
    };
    for (variants, 0..) |x, i| for (variants[0..i]) |y| try testing.expect(!std.mem.eql(u8, &x, &y));
    try testing.expectEqualSlices(u8, &base, &targetStoreDigest(module_a, &.{ "go.work.sum", "app/go.sum" }, &.{ sum_a, sum_b }, "linux", "x86_64"));
}

test "Platform.parse splits <os>-<arch>" {
    const p = Platform.parse("linux-x86_64").?;
    try testing.expectEqualStrings("linux", p.os);
    try testing.expectEqualStrings("x86_64", p.arch);
    try testing.expect(Platform.parse("linux") == null);
    try testing.expect(Platform.parse("-x86_64") == null);
}
