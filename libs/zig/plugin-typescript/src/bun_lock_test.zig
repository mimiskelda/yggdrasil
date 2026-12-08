const std = @import("std");
const testing = std.testing;
const bun_lock = @import("bun_lock.zig");

const Package = bun_lock.Package;
const ParseError = bun_lock.ParseError;
const matchesPlatform = bun_lock.matchesPlatform;
const npmOs = bun_lock.npmOs;
const npmCpu = bun_lock.npmCpu;
const cacheFolderName = bun_lock.cacheFolderName;
const wyhash11 = bun_lock.wyhash11;

const hello_sri = "sha512-m3HSJL1i83hdltRq0+o9czGb+8KJDKra4t/3JRlnPKcjI8PZm6XBHXx6zG4UuMXaDEZjR1wuXDre9G9zvN7AQw==";
const world_sri = "sha512-EYU99A9LK5GdOBX2R5LljQhmN2eklLy7OMCyOJ2RQLuxcCgbSoR753V73hLJzQBUzjZS0K06GgySurtpeYJG7g==";

fn expectParseError(expected: ParseError, bytes: []const u8, needle: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var msg: []const u8 = "";
    try testing.expectError(expected, bun_lock.parse(arena.allocator(), bytes, "https://registry.npmjs.org", &msg));
    if (std.mem.find(u8, msg, needle) == null) {
        std.debug.print("message \"{s}\" lacks \"{s}\"\n", .{ msg, needle });
        return error.TestUnexpectedMessage;
    }
}

fn parseOk(arena: *std.heap.ArenaAllocator, bytes: []const u8, registry: []const u8) ![]const Package {
    var msg: []const u8 = "";
    return bun_lock.parse(arena.allocator(), bytes, registry, &msg);
}

fn entryLockfile(comptime entry: []const u8) []const u8 {
    return "{ \"lockfileVersion\": 1, \"packages\": { \"x\": " ++ entry ++ " } }";
}

test "parse reads npm packages with resolved urls, integrity and platform meta, sorted and deduplicated" {
    const lock =
        \\{
        \\  "lockfileVersion": 1,
        \\  "workspaces": {
        \\    "": { "name": "root", "dependencies": { "citty": "^0.2.2", }, },
        \\  },
        \\  "packages": {
        \\    "typescript": ["typescript@5.9.3", "", { "bin": { "tsc": "bin/tsc" } }, "
    ++ hello_sri ++
        \\"],
        \\    "citty": ["citty@0.2.2", "", {}, "
    ++ world_sri ++
        \\",],
        \\    "@octokit/plugin-paginate-rest": ["@octokit/plugin-paginate-rest@11.4.4-cjs.2", "", { "peerDependencies": { "@octokit/core": ">=6" } }, "
    ++ hello_sri ++
        \\"],
        \\    "my-lib": ["my-lib@workspace:libs/ts/my-lib"],
        \\    "a/typescript": ["typescript@5.9.3", "", {}, "
    ++ hello_sri ++
        \\"],
        \\    "@esbuild/darwin-arm64": ["@esbuild/darwin-arm64@0.25.0", "", { "os": "darwin", "cpu": ["arm64"], }, "
    ++ world_sri ++
        \\"],
        \\    "mirror": ["mirror@1.0.0+build.7", "https://mirror.example/mirror-1.0.0.tgz", {}, "
    ++ world_sri ++
        \\"],
        \\  },
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const packages = try parseOk(&arena, lock, "https://registry.npmjs.org/");

    const want = [_]struct { folder: []const u8, url: []const u8 }{
        .{ .folder = "@esbuild/darwin-arm64@0.25.0@@@1", .url = "https://registry.npmjs.org/@esbuild/darwin-arm64/-/darwin-arm64-0.25.0.tgz" },
        .{ .folder = "@octokit/plugin-paginate-rest@11.4.4-0e40aeb971250b85@@@1", .url = "https://registry.npmjs.org/@octokit/plugin-paginate-rest/-/plugin-paginate-rest-11.4.4-cjs.2.tgz" },
        .{ .folder = "citty@0.2.2@@@1", .url = "https://registry.npmjs.org/citty/-/citty-0.2.2.tgz" },
        .{ .folder = "mirror@1.0.0+BAA767C3E245FB17@@@1", .url = "https://mirror.example/mirror-1.0.0.tgz" },
        .{ .folder = "typescript@5.9.3@@@1", .url = "https://registry.npmjs.org/typescript/-/typescript-5.9.3.tgz" },
    };
    try testing.expectEqual(want.len, packages.len);
    for (want, packages) |w, p| {
        try testing.expectEqualStrings(w.folder, p.cache_folder);
        try testing.expectEqualStrings(w.url, p.url);
    }

    const esbuild = packages[0];
    try testing.expectEqualStrings("@esbuild/darwin-arm64", esbuild.name);
    try testing.expectEqual(1, esbuild.os.len);
    try testing.expectEqualStrings("darwin", esbuild.os[0]);
    try testing.expectEqualStrings("arm64", esbuild.cpu[0]);
    try testing.expect(matchesPlatform(esbuild, "darwin", "arm64"));
    try testing.expect(!matchesPlatform(esbuild, "linux", "arm64"));

    const octokit = packages[1];
    try testing.expectEqualStrings("11.4.4-cjs.2", octokit.version);
    try testing.expectEqualSlices(u8, &.{ 0x9b, 0x71, 0xd2, 0x24, 0xbd, 0x62 }, octokit.integrity[0..6]);
    try testing.expectEqual(0, octokit.os.len);

    try testing.expectEqualStrings("1.0.0+build.7", packages[3].version);
}

test "parse accepts a lockfile without npm packages" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const packages = try parseOk(&arena,
        \\{ "lockfileVersion": 2, "packages": { "app": ["app@workspace:apps/app"], "l": ["l@link:../l"], }, }
    , "https://registry.npmjs.org");
    try testing.expectEqual(0, packages.len);
}

test "parse rejects malformed lockfiles with a message" {
    try expectParseError(error.InvalidLockfile, "{ \"lockfileVersion\": 1, ", "not valid JSON");
    try expectParseError(error.InvalidLockfile, "{ \"lockfileVersion\": 1 }", "missing \"packages\"");
    try expectParseError(error.UnsupportedLockfileVersion, "{ \"lockfileVersion\": 3, \"packages\": {} }", "lockfileVersion 3");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@1.0.0\", \"\", {}]"), "package \"x\": expected [id, url, meta, integrity]");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@1.0.0\", \"\", {}, \"sha1-qZk+NkcGgWq6PiVxeFDCbJzQ2J0=\"]"), "package \"x\": integrity");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@1.0.0\", \"\", {}, \"sha512-!!!!\"]"), "package \"x\": integrity");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@1.0.0\", \"\", {}, \"sha512-qZk+NkcGgWq6PiVxeFDCbJzQ2J0=\"]"), "package \"x\": integrity");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@1.0\", \"\", {}, \"" ++ hello_sri ++ "\"]"), "invalid version \"1.0\"");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@^1.0.0\", \"\", {}, \"" ++ hello_sri ++ "\"]"), "invalid version");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@1.0.0-\", \"\", {}, \"" ++ hello_sri ++ "\"]"), "invalid version");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"../x@1.0.0\", \"\", {}, \"" ++ hello_sri ++ "\"]"), "invalid package name");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@1.0.0\", \"\", { \"os\": 1 }, \"" ++ hello_sri ++ "\"]"), "\"os\"");
    try expectParseError(error.UnsupportedDependency, entryLockfile("[\"x@github:o/x#abc\", {}, \"o-x-abc\"]"), "package \"x\": git and tarball-URL");
    try expectParseError(error.UnsupportedDependency, entryLockfile("[\"x@git+https://h/x.git#abc\", {}, \"abc\"]"), "not supported");
    try expectParseError(error.UnsupportedDependency, entryLockfile("[\"x@https://h/x.tgz\", {}]"), "not supported");
    try expectParseError(error.InvalidLockfile,
        \\{ "lockfileVersion": 1, "packages": {
        \\  "x": ["x@1.0.0", "", {}, "
    ++ hello_sri ++
        \\"],
        \\  "y/x": ["x@1.0.0", "", {}, "
    ++ world_sri ++
        \\"] } }
    , "conflicting integrity for \"x@1.0.0\"");
}

test "trailing-comma stripping leaves commas inside strings alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try bun_lock.stripTrailingCommas(arena.allocator(), "{\"a\": \"x,}\", \"b\": [\"\\\",]\", 1, ], }");
    try testing.expectEqualStrings("{\"a\": \"x,}\", \"b\": [\"\\\",]\", 1 ] }", out);
}

test "matchesPlatform follows npm os/cpu rules" {
    const P = struct {
        fn pkg(os: []const []const u8, cpu: []const []const u8) Package {
            return .{ .name = "p", .version = "1.0.0", .url = "", .sri = "", .integrity = @splat(0), .os = os, .cpu = cpu, .cache_folder = "" };
        }
    };
    try testing.expect(matchesPlatform(P.pkg(&.{}, &.{}), "linux", "x64"));
    try testing.expect(matchesPlatform(P.pkg(&.{ "darwin", "linux" }, &.{"x64"}), "linux", "x64"));
    try testing.expect(!matchesPlatform(P.pkg(&.{"darwin"}, &.{}), "linux", "x64"));
    try testing.expect(!matchesPlatform(P.pkg(&.{}, &.{"arm64"}), "linux", "x64"));
    try testing.expect(!matchesPlatform(P.pkg(&.{"!linux"}, &.{}), "linux", "x64"));
    try testing.expect(matchesPlatform(P.pkg(&.{"!win32"}, &.{}), "linux", "x64"));
    try testing.expect(!matchesPlatform(P.pkg(&.{ "!win32", "darwin" }, &.{}), "linux", "x64"));
    try testing.expect(!matchesPlatform(P.pkg(&.{"none"}, &.{}), "linux", "x64"));
    try testing.expect(!matchesPlatform(P.pkg(&.{}, &.{"none"}), "darwin", "arm64"));
}

test "npmOs and npmCpu map Zig names onto npm names" {
    try testing.expectEqualStrings("darwin", npmOs("macos").?);
    try testing.expectEqualStrings("linux", npmOs("linux").?);
    try testing.expect(npmOs("windows") == null);
    try testing.expectEqualStrings("arm64", npmCpu("aarch64").?);
    try testing.expectEqualStrings("x64", npmCpu("x86_64").?);
    try testing.expect(npmCpu("riscv64") == null);
}

test "cacheFolderName matches Bun's install cache" {
    var buf: [256]u8 = undefined;
    const cases = [_][3][]const u8{
        .{ "@octokit/plugin-paginate-rest", "11.4.4-cjs.2", "@octokit/plugin-paginate-rest@11.4.4-0e40aeb971250b85@@@1" },
        .{ "@octokit/plugin-rest-endpoint-methods", "13.3.2-cjs.1", "@octokit/plugin-rest-endpoint-methods@13.3.2-ec7b5e1ef906f68d@@@1" },
        .{ "youch", "4.1.0-beta.10", "youch@4.1.0-34e818d16cdc73f9@@@1" },
        .{ "citty", "0.2.2", "citty@0.2.2@@@1" },
        .{ "b", "1.2.3-cjs.2+cjs.1", "b@1.2.3-0e40aeb971250b85+EC7B5E1EF906F68D@@@1" },
    };
    for (cases) |c| try testing.expectEqualStrings(c[2], try cacheFolderName(&buf, c[0], c[1]));
    try testing.expectError(error.InvalidVersion, cacheFolderName(&buf, "x", "1.2"));
    try testing.expectError(error.NoSpaceLeft, cacheFolderName(buf[0..8], "citty", "0.2.2"));
}

test "wyhash11 matches Bun's legacy wyhash on every tail length" {
    const cases = [_]struct { []const u8, u64 }{
        .{ "", 0x0000000000000000 },
        .{ "a", 0x69f6286685d0d6e0 },
        .{ "ab", 0x83074df148a8c19d },
        .{ "abc", 0xc5f18ba91f94800d },
        .{ "abcd", 0xbd57b69d939e1f3b },
        .{ "abcde", 0xd2cdff7bd1325d90 },
        .{ "abcdef", 0x68915510e506e794 },
        .{ "abcdefg", 0xe0dba9141ef76174 },
        .{ "abcdefgh", 0x1e231959078545d1 },
        .{ "abcdefghi", 0x1d7ef2ffcbb16f04 },
        .{ "abcdefghijklmnop", 0x5d9bbb82f5d6c2ce },
        .{ "abcdefghijklmnopq", 0x5922607915c550e7 },
        .{ "abcdefghijklmnopqrstuvwxyz01234", 0xc8c07a13e08fc523 },
        .{ "abcdefghijklmnopqrstuvwxyz012345", 0xdecb2e4157851366 },
        .{ "abcdefghijklmnopqrstuvwxyz0123456", 0xbd47d2fe8cbdaa37 },
        .{ "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ+/abcdefghij", 0xb2c49ceedd5f8c6c },
        .{ "cjs.2", 0x0e40aeb971250b85 },
        .{ "cjs.1", 0xec7b5e1ef906f68d },
        .{ "beta.10", 0x34e818d16cdc73f9 },
    };
    for (cases) |c| try testing.expectEqual(c[1], wyhash11(0, c[0]));
}

test "parse rejects versions with leading zeros, which would share another version's cache folder" {
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@1.02.0\", \"\", {}, \"" ++ hello_sri ++ "\"]"), "invalid version \"1.02.0\"");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@01.2.0\", \"\", {}, \"" ++ hello_sri ++ "\"]"), "invalid version");
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("x@0.10.0@@@1", try cacheFolderName(&buf, "x", "0.10.0"));
    try testing.expectError(error.InvalidVersion, cacheFolderName(&buf, "x", "0.010.0"));
}

test "parse rejects a lockfile with comments instead of misreading it" {
    try expectParseError(error.InvalidLockfile,
        \\{ "lockfileVersion": 1, // "a, }
        \\  "packages": {}, }
    , "not valid JSON");
    try expectParseError(error.InvalidLockfile, "{ \"lockfileVersion\": 1, /* , ] */ \"packages\": {} }", "not valid JSON");
}
