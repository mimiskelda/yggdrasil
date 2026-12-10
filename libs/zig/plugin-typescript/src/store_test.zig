const std = @import("std");
const testing = std.testing;
const root = @import("root.zig");
const store = @import("store.zig");

const hello_sri = "sha512-m3HSJL1i83hdltRq0+o9czGb+8KJDKra4t/3JRlnPKcjI8PZm6XBHXx6zG4UuMXaDEZjR1wuXDre9G9zvN7AQw==";
const world_sri = "sha512-EYU99A9LK5GdOBX2R5LljQhmN2eklLy7OMCyOJ2RQLuxcCgbSoR753V73hLJzQBUzjZS0K06GgySurtpeYJG7g==";

const lock_file =
    \\{
    \\  "lockfileVersion": 1,
    \\  "workspaces": {
    \\    "": { "name": "root", "dependencies": { "youch": "^4.1.0-beta.10", }, },
    \\  },
    \\  "packages": {
    \\    "app": ["app@workspace:apps/app"],
    \\    "@octokit/plugin-paginate-rest": ["@octokit/plugin-paginate-rest@11.4.4-cjs.2", "", { "peerDependencies": { "@octokit/core": ">=6" } }, "
++ hello_sri ++
    \\"],
    \\    "youch": ["youch@4.1.0-beta.10", "", {}, "
++ world_sri ++
    \\"],
    \\    "mirror": ["mirror@1.0.0+build.7", "https://mirror.example/mirror-1.0.0.tgz", {}, "
++ world_sri ++
    \\"],
    \\    "@esbuild/darwin-arm64": ["@esbuild/darwin-arm64@0.25.0", "", { "os": "darwin", "cpu": ["arm64"], }, "
++ hello_sri ++
    \\"],
    \\    "@esbuild/linux-x64": ["@esbuild/linux-x64@0.25.0", "", { "os": "linux", "cpu": "x64" }, "
++ world_sri ++
    \\"],
    \\    "fsevents": ["fsevents@2.3.3", "", { "os": ["!linux"] }, "
++ hello_sri ++
    \\"],
    \\    "x/youch": ["youch@4.1.0-beta.10", "", {}, "
++ world_sri ++
    \\"],
    \\  },
    \\}
;

const Lockfile = struct { path: []const u8, contents: []const u8 };

const Call = struct {
    protocol: i64 = 3,
    request: []const u8 = "store",
    lock: []const u8 = lock_file,
    lockfiles: ?[]const Lockfile = null,
    os: []const u8 = "macos",
    arch: []const u8 = "aarch64",
    round: i64 = 0,
};

fn send(a: std.mem.Allocator, c: Call) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    try jws.write(.{
        .protocol = c.protocol,
        .request = c.request,
        .store = "//:bun-workspace",
        .lockfiles = c.lockfiles orelse &[_]Lockfile{.{ .path = "bun.lock", .contents = c.lock }},
        .platform = .{ .os = c.os, .arch = c.arch },
        .round = c.round,
    });
    return store.respond(a, out.written());
}

fn expectReply(c: Call, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(expected, try send(arena.allocator(), c));
}

fn expectError(c: Call, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try std.json.parseFromSliceLeaky(struct { protocol: i64, @"error": []const u8 }, a, try send(a, c), .{});
    try testing.expectEqual(3, parsed.protocol);
    try testing.expectEqualStrings(expected, parsed.@"error");
}

fn archive(comptime url: []const u8, comptime sri: []const u8, comptime dest: []const u8) []const u8 {
    return "{\"url\":\"" ++ url ++ "\",\"integrity\":\"" ++ sri ++ "\",\"format\":\"tar_gz\",\"strip_components\":1,\"normalize\":true,\"dest\":\"" ++ dest ++ "\"}";
}

fn storeReply(comptime archives: []const []const u8) []const u8 {
    comptime var list: []const u8 = "";
    inline for (archives, 0..) |a, i| list = list ++ (if (i == 0) "" else ",") ++ a;
    return "{\"protocol\":3,\"store\":{\"archives\":[" ++ list ++ "],\"files\":[],\"check\":false,\"read_only\":false}}";
}

const esbuild_darwin = archive("https://registry.npmjs.org/@esbuild/darwin-arm64/-/darwin-arm64-0.25.0.tgz", hello_sri, "@esbuild/darwin-arm64@0.25.0@@@1");
const esbuild_linux = archive("https://registry.npmjs.org/@esbuild/linux-x64/-/linux-x64-0.25.0.tgz", world_sri, "@esbuild/linux-x64@0.25.0@@@1");
const octokit = archive("https://registry.npmjs.org/@octokit/plugin-paginate-rest/-/plugin-paginate-rest-11.4.4-cjs.2.tgz", hello_sri, "@octokit/plugin-paginate-rest@11.4.4-0e40aeb971250b85@@@1");
const fsevents = archive("https://registry.npmjs.org/fsevents/-/fsevents-2.3.3.tgz", hello_sri, "fsevents@2.3.3@@@1");
const mirror = archive("https://mirror.example/mirror-1.0.0.tgz", world_sri, "mirror@1.0.0+BAA767C3E245FB17@@@1");
const youch = archive("https://registry.npmjs.org/youch/-/youch-4.1.0-beta.10.tgz", world_sri, "youch@4.1.0-34e818d16cdc73f9@@@1");

test "store unpacks each npm package of the platform into Bun's cache folder, pinned by its bun.lock integrity" {
    try expectReply(.{}, storeReply(&.{ esbuild_darwin, octokit, fsevents, mirror, youch }));
    try expectReply(.{ .os = "linux", .arch = "x86_64" }, storeReply(&.{ esbuild_linux, octokit, mirror, youch }));
    try expectReply(.{ .os = "linux", .arch = "aarch64" }, storeReply(&.{ octokit, mirror, youch }));
}

test "store returns no archives for a lockfile with only workspace packages" {
    try expectReply(.{ .lock = "{ \"lockfileVersion\": 2, \"packages\": { \"app\": [\"app@workspace:apps/app\"] } }" }, storeReply(&.{}));
}

test "store reports a malformed or unsupported bun.lock under its path" {
    try expectError(.{ .lock = "{ \"lockfileVersion\": 1, " }, "bun.lock: not valid JSON (UnexpectedEndOfInput)");
    try expectError(.{ .lock = "{ \"lockfileVersion\": 3, \"packages\": {} }" }, "bun.lock: unsupported lockfileVersion 3 (expected 1 or 2)");
    try expectError(
        .{ .lock = "{ \"lockfileVersion\": 1, \"packages\": { \"x\": [\"x@github:o/x#abc\", {}, \"o-x-abc\"] } }" },
        "bun.lock: package \"x\": git and tarball-URL dependencies are not supported",
    );
    try expectError(
        .{ .lock = "{ \"lockfileVersion\": 1, \"packages\": { \"x\": [\"x@1.0.0\", \"\", {}, \"sha1-qZk+NkcGgWq6PiVxeFDCbJzQ2J0=\"] } }" },
        "bun.lock: package \"x\": integrity must be \"sha512-<base64 of 64 bytes>\"",
    );
}

test "store refuses a platform npm has no name for" {
    try expectError(.{ .os = "windows", .arch = "x86_64" }, "unsupported platform: no npm name for os \"windows\" (arch \"x86_64\")");
    try expectError(.{ .os = "linux", .arch = "riscv64" }, "unsupported platform: no npm name for arch \"riscv64\" (os \"linux\")");
}

test "store refuses anything but exactly one lock file, naming those it was given" {
    try expectError(
        .{ .lockfiles = &.{ .{ .path = "bun.lock", .contents = lock_file }, .{ .path = "apps/web/bun.lock", .contents = lock_file } } },
        "store \"//:bun-workspace\" takes exactly one lock file and was given 2: bun.lock, apps/web/bun.lock",
    );
    try expectError(.{ .lockfiles = &.{} }, "store \"//:bun-workspace\" takes exactly one lock file and was given 0");
}

test "store refuses another protocol, request or round" {
    try expectError(.{ .protocol = 2 }, "unsupported store protocol 2");
    try expectError(.{ .request = "check" }, "unknown store request \"check\"");
    try expectError(.{ .round = 1 }, "unexpected store round 1: a bun.lock store takes 1 round");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try std.json.parseFromSliceLeaky(struct { protocol: i64, @"error": []const u8 }, a, try store.respond(a, "{\"protocol\":3}"), .{});
    try testing.expectEqualStrings("malformed store request: MissingField", parsed.@"error");
}

test "plugin advertises sync protocol 2, store protocol 3 and affected protocol 2" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("{\"protocol\":1,\"capabilities\":{\"sync\":2,\"store\":3,\"affected\":2}}", try root.plugin(a, "{\"protocol\":1,\"request\":\"plugin\"}"));
    try testing.expectEqualStrings("{\"protocol\":1,\"error\":\"unsupported protocol\"}", try root.plugin(a, "{\"protocol\":2,\"request\":\"plugin\"}"));
}
