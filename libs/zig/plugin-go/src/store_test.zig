const std = @import("std");
const testing = std.testing;
const store = @import("store.zig");

const Lockfile = store.Lockfile;
const Entry = store.Entry;

const toml_zip = "h1:dRaEfpa2VI55EwlIW72hMRHdWouJeRF7TPYhI+AUQjk=";
const toml_mod = "h1:ukJfTF/6rtPPRCnwkur4qwRxa8vTRFBF0uk2lLoLwho=";
const toml_mod_sha256 = "45d78b80571999b6a258da0f21673da39e6b501349c033a4acd169437411d733";
const toml_lines = "github.com/BurntSushi/toml v1.6.0 " ++ toml_zip ++ "\ngithub.com/BurntSushi/toml v1.6.0/go.mod " ++ toml_mod ++ "\n";

const lib_zip = "h1:0wFrzV1LBqPG358z0rqsb9akqyUFpl5B8MGJFML4VGI=";
const lib_zip_without_x = "h1:0QK2C8paSIkpPkqNAkhybMlcn7YIJ+NmA8vFrarYv0s=";
const lib_mod = "h1:UYTp2z9X59tntqYkBJv9bAmnCZnFfPG3l1SAdYXddGw=";
const lib_go_mod_sha256 = "128c36040d64102540b8bf04fe7bb16c195d74b464b1fe279ff6aedae7b38ecf";
const lib_go_sha256 = "6d5de2f89b37d300a3aea78915deab1ef26054b0edd6324ecfc6b168abd8a0ae";
const x_go_sha256 = "3ea66a23367f14bd3e79ebd5c296779a4c3c40ef3a2035e23863b56ab5894bc5";
const lib_lines = "example.com/Mixed/lib v1.0.0-RC.1 " ++ lib_zip ++ "\nexample.com/Mixed/lib v1.0.0-RC.1/go.mod " ++ lib_mod ++ "\n";
const lib_dir = "example.com/!mixed/lib@v1.0.0-!r!c.1";
const lib_mod_dest = "cache/download/example.com/!mixed/lib/@v/v1.0.0-!r!c.1.mod";

const Call = struct {
    protocol: i64 = store.protocol_version,
    request: []const u8 = "store",
    lockfiles: []const Lockfile,
    round: i64 = 0,
    listing: []const Entry = &.{},
};

fn send(a: std.mem.Allocator, c: Call) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    try jws.write(.{
        .protocol = c.protocol,
        .request = c.request,
        .store = "go_modules",
        .lockfiles = c.lockfiles,
        .platform = .{ .os = "linux", .arch = "x86_64" },
        .round = c.round,
        .responses = &[_]i32{},
        .listing = c.listing,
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
    try testing.expectEqual(@as(i64, 3), parsed.protocol);
    try testing.expectEqualStrings(expected, parsed.@"error");
}

const Plan = struct {
    protocol: i64,
    store: struct {
        archives: []const struct { url: []const u8, checked: []const u8, format: []const u8, strip_components: u32 = 0, dest: []const u8 },
        files: []const struct { path: []const u8, contents: []const u8 },
        check: bool,
    },
};

fn parsePlan(a: std.mem.Allocator, c: Call) !Plan {
    return std.json.parseFromSliceLeaky(Plan, a, try send(a, c), .{});
}

test "the plan for one module downloads its go.mod and zip, pinned by checked, and writes .info and .ziphash" {
    try expectReply(.{ .lockfiles = &.{.{ .path = "go.sum", .contents = toml_lines }} }, "{\"protocol\":3,\"store\":{\"archives\":[" ++
        "{\"url\":\"https://proxy.golang.org/github.com/!burnt!sushi/toml/@v/v1.6.0.mod\",\"checked\":\"" ++ toml_mod ++ "\",\"format\":\"file\",\"dest\":\"cache/download/github.com/!burnt!sushi/toml/@v/v1.6.0.mod\"}," ++
        "{\"url\":\"https://proxy.golang.org/github.com/!burnt!sushi/toml/@v/v1.6.0.zip\",\"checked\":\"" ++ toml_zip ++ "\",\"format\":\"zip\",\"strip_components\":3,\"dest\":\"github.com/!burnt!sushi/toml@v1.6.0\"}]," ++
        "\"files\":[" ++
        "{\"path\":\"cache/download/github.com/!burnt!sushi/toml/@v/v1.6.0.info\",\"contents\":\"{\\\"Version\\\":\\\"v1.6.0\\\",\\\"Time\\\":\\\"0001-01-01T00:00:00Z\\\"}\"}," ++
        "{\"path\":\"cache/download/github.com/!burnt!sushi/toml/@v/v1.6.0.ziphash\",\"contents\":\"" ++ toml_zip ++ "\"}]," ++
        "\"check\":true}}");
}

test "the .info file is the RevInfo Go marshals for the unescaped version without a time" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const plan = try parsePlan(arena.allocator(), .{ .lockfiles = &.{.{ .path = "go.sum", .contents = lib_lines }} });
    try testing.expectEqualStrings("cache/download/example.com/!mixed/lib/@v/v1.0.0-!r!c.1.info", plan.store.files[0].path);
    try testing.expectEqualStrings("{\"Version\":\"v1.0.0-RC.1\",\"Time\":\"0001-01-01T00:00:00Z\"}", plan.store.files[0].contents);
    try testing.expectEqualStrings("cache/download/example.com/!mixed/lib/@v/v1.0.0-!r!c.1.ziphash", plan.store.files[1].path);
    try testing.expectEqualStrings(lib_zip, plan.store.files[1].contents);
    try testing.expectEqualStrings("https://proxy.golang.org/example.com/!mixed/lib/@v/v1.0.0-!r!c.1.zip", plan.store.archives[1].url);
    try testing.expectEqualStrings(lib_dir, plan.store.archives[1].dest);
    try testing.expectEqualStrings(lib_mod_dest, plan.store.archives[0].dest);
}

test "strip_components is the number of elements of the module path" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const lock = "rsc.io v1.0.0 " ++ lib_zip ++ "\ngolang.org/x/tools/gopls v0.1.0 " ++ lib_zip ++ "\na.example/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p v1.0.0 " ++ lib_zip ++ "\n";
    const plan = try parsePlan(arena.allocator(), .{ .lockfiles = &.{.{ .path = "go.sum", .contents = lock }} });
    try testing.expectEqual(@as(usize, 3), plan.store.archives.len);
    try testing.expectEqualStrings("a.example/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p@v1.0.0", plan.store.archives[0].dest);
    try testing.expectEqual(@as(u32, 16), plan.store.archives[0].strip_components);
    try testing.expectEqualStrings("golang.org/x/tools/gopls@v0.1.0", plan.store.archives[1].dest);
    try testing.expectEqual(@as(u32, 4), plan.store.archives[1].strip_components);
    try testing.expectEqualStrings("rsc.io@v1.0.0", plan.store.archives[2].dest);
    try testing.expectEqual(@as(u32, 1), plan.store.archives[2].strip_components);
}

test "a module path of more than 16 elements is an error naming the module" {
    try expectError(.{ .lockfiles = &.{.{ .path = "go.sum", .contents = "a.example/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p/q v1.0.0 " ++ lib_zip ++ "\n" }} }, "module a.example/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p/q has 17 path elements; a store archive strips at most 16");
}

test "the plan is the sorted union of every lock file, with duplicates once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const plan = try parsePlan(arena.allocator(), .{ .lockfiles = &.{
        .{ .path = "go.work.sum", .contents = "" },
        .{ .path = "app/go.sum", .contents = toml_lines ++ "example.com/Mixed/lib v1.0.0-RC.1/go.mod " ++ lib_mod ++ "\n" },
        .{ .path = "lib/go.sum", .contents = "\n" ++ lib_lines ++ "github.com/BurntSushi/toml v1.6.0/go.mod " ++ toml_mod ++ "\n" },
    } });
    const dests = [_][]const u8{ lib_mod_dest, lib_dir, "cache/download/github.com/!burnt!sushi/toml/@v/v1.6.0.mod", "github.com/!burnt!sushi/toml@v1.6.0" };
    try testing.expectEqual(dests.len, plan.store.archives.len);
    for (dests, plan.store.archives) |d, archive| try testing.expectEqualStrings(d, archive.dest);
    try testing.expectEqual(dests.len, plan.store.files.len);
    try testing.expect(plan.store.check);
}

test "the same module version pinned to different hashes in two lock files names both" {
    try expectError(.{ .lockfiles = &.{
        .{ .path = "app/go.sum", .contents = toml_lines },
        .{ .path = "lib/go.sum", .contents = "github.com/BurntSushi/toml v1.6.0/go.mod " ++ lib_mod ++ "\n" },
    } }, "github.com/BurntSushi/toml v1.6.0/go.mod: app/go.sum:2 pins " ++ toml_mod ++ " but lib/go.sum:1 pins " ++ lib_mod);
}

test "empty lock files make an empty store" {
    try expectReply(.{ .lockfiles = &.{ .{ .path = "go.work.sum", .contents = "" }, .{ .path = "app/go.sum", .contents = "" } } }, "{\"protocol\":3,\"store\":{\"archives\":[],\"files\":[],\"check\":true}}");
}

test "a malformed lock file fails naming it and the line" {
    try expectError(.{ .lockfiles = &.{ .{ .path = "go.work.sum", .contents = "" }, .{ .path = "app/go.sum", .contents = toml_lines ++ "rsc.io/quote v1.5.2 h2:x\n" } } }, "app/go.sum:3: hash \"h2:x\" of rsc.io/quote v1.5.2 is not an h1: hash");
}

test "another protocol, request or round is refused" {
    const lockfiles = &[_]Lockfile{.{ .path = "go.sum", .contents = toml_lines }};
    try expectError(.{ .protocol = 2, .lockfiles = lockfiles }, "unsupported store protocol 2");
    try expectError(.{ .request = "fetch", .lockfiles = lockfiles }, "unknown store request \"fetch\"");
    try expectError(.{ .round = 1, .lockfiles = lockfiles }, "unexpected store round 1: the Go module store fetches nothing");
}

const lib_listing = [_]Entry{
    .{ .path = lib_mod_dest, .sha256 = lib_go_mod_sha256 },
    .{ .path = lib_dir ++ "/go.mod", .sha256 = lib_go_mod_sha256 },
    .{ .path = lib_dir ++ "/internal/x/x.go", .sha256 = x_go_sha256 },
    .{ .path = lib_dir ++ "/lib.go", .sha256 = lib_go_sha256 },
    .{ .path = "cache/download/example.com/!mixed/lib/@v/v1.0.0-!r!c.1.info", .sha256 = lib_go_sha256 },
    .{ .path = "cache/download/example.com/!mixed/lib/@v/v1.0.0-!r!c.1.ziphash", .sha256 = lib_go_sha256 },
    .{ .path = "cache/download/github.com/!burnt!sushi/toml/@v/v1.6.0.mod", .sha256 = toml_mod_sha256 },
};

const check_locks = &[_]Lockfile{
    .{ .path = "go.work.sum", .contents = "github.com/BurntSushi/toml v1.6.0/go.mod " ++ toml_mod ++ "\n" },
    .{ .path = "lib/go.sum", .contents = lib_lines },
};

test "the check round verifies every module whose files hash to its pin" {
    try expectReply(.{ .request = "check", .lockfiles = check_locks, .round = 1, .listing = &lib_listing }, "{\"protocol\":3,\"ok\":true,\"verified\":[\"" ++ lib_mod_dest ++ "\",\"" ++ lib_dir ++ "\",\"cache/download/github.com/!burnt!sushi/toml/@v/v1.6.0.mod\"]}");
}

test "the check round does not depend on the listing's order or the case of its hashes" {
    var shuffled = lib_listing;
    std.mem.reverse(Entry, &shuffled);
    shuffled[2].sha256 = "3EA66A23367F14BD3E79EBD5C296779A4C3C40EF3A2035E23863B56AB5894BC5";
    try expectReply(.{ .request = "check", .lockfiles = check_locks, .listing = &shuffled }, "{\"protocol\":3,\"ok\":true,\"verified\":[\"" ++ lib_mod_dest ++ "\",\"" ++ lib_dir ++ "\",\"cache/download/github.com/!burnt!sushi/toml/@v/v1.6.0.mod\"]}");
}

test "the check round rejects a changed file" {
    var listing = lib_listing;
    listing[2].sha256 = lib_go_sha256;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const reply = try send(arena.allocator(), .{ .request = "check", .lockfiles = check_locks, .listing = &listing });
    try testing.expect(std.mem.startsWith(u8, reply, "{\"protocol\":3,\"error\":\"example.com/Mixed/lib v1.0.0-RC.1: lib/go.sum:1 pins " ++ lib_zip ++ " but the store's " ++ lib_dir ++ " hashes to h1:"));
}

test "the check round rejects a missing file" {
    const listing = [_]Entry{ lib_listing[0], lib_listing[1], lib_listing[3], lib_listing[6] };
    try expectError(.{ .request = "check", .lockfiles = check_locks, .listing = &listing }, "example.com/Mixed/lib v1.0.0-RC.1: lib/go.sum:1 pins " ++ lib_zip ++ " but the store's " ++ lib_dir ++ " hashes to " ++ lib_zip_without_x);
}

test "the check round rejects an extra file" {
    const listing = lib_listing ++ [_]Entry{.{ .path = lib_dir ++ "/extra.go", .sha256 = lib_go_sha256 }};
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const reply = try send(arena.allocator(), .{ .request = "check", .lockfiles = check_locks, .listing = &listing });
    try testing.expect(std.mem.startsWith(u8, reply, "{\"protocol\":3,\"error\":\"example.com/Mixed/lib v1.0.0-RC.1: lib/go.sum:1 pins " ++ lib_zip ++ " but the store's " ++ lib_dir ++ " hashes to h1:"));
}

test "the check round rejects a changed go.mod download" {
    var listing = lib_listing;
    listing[6].sha256 = lib_go_mod_sha256;
    try expectError(.{ .request = "check", .lockfiles = check_locks, .listing = &listing }, "github.com/BurntSushi/toml v1.6.0/go.mod: go.work.sum:1 pins " ++ toml_mod ++ " but the store's cache/download/github.com/!burnt!sushi/toml/@v/v1.6.0.mod hashes to " ++ lib_mod);
}

test "the check round rejects a missing go.mod download" {
    const listing = lib_listing[0..6];
    try expectError(.{ .request = "check", .lockfiles = check_locks, .listing = listing }, "github.com/BurntSushi/toml v1.6.0/go.mod: the store has no cache/download/github.com/!burnt!sushi/toml/@v/v1.6.0.mod");
}

test "the check round rejects a listing hash that is not sha256 hex" {
    var listing = lib_listing;
    listing[1].sha256 = "xyz";
    try expectError(.{ .request = "check", .lockfiles = check_locks, .listing = &listing }, "store listing: invalid sha256 \"xyz\" for " ++ lib_dir ++ "/go.mod");
}

test "the check round rejects a module file whose name contains a newline, even when the forged hash matches" {
    const forged = "go.mod\n" ++ x_go_sha256 ++ "  example.com/Mixed/lib@v1.0.0-RC.1/internal/x/x.go";
    var files = [_]Entry{
        .{ .path = "example.com/Mixed/lib@v1.0.0-RC.1/" ++ forged, .sha256 = lib_go_mod_sha256 },
        .{ .path = "example.com/Mixed/lib@v1.0.0-RC.1/lib.go", .sha256 = lib_go_sha256 },
    };
    const forged_hash = try store.hash1(testing.allocator, &files);
    defer testing.allocator.free(forged_hash);
    try testing.expectEqualStrings(lib_zip, forged_hash);
    const listing = [_]Entry{ lib_listing[0], .{ .path = lib_dir ++ "/" ++ forged, .sha256 = lib_go_mod_sha256 }, lib_listing[3], lib_listing[6] };
    try expectError(.{ .request = "check", .lockfiles = check_locks, .listing = &listing }, "example.com/Mixed/lib v1.0.0-RC.1: the store's " ++ lib_dir ++ " has a file whose name contains a newline: \"" ++ lib_dir ++ "/go.mod\\n" ++ x_go_sha256 ++ "  example.com/Mixed/lib@v1.0.0-RC.1/internal/x/x.go\"");
}

test "the check round rejects the store when any listed file name contains a newline" {
    const listing = lib_listing ++ [_]Entry{.{ .path = "cache/download/evil\nname", .sha256 = lib_go_sha256 }};
    try expectError(.{ .request = "check", .lockfiles = check_locks, .listing = &listing }, "store listing: a file name contains a newline: \"cache/download/evil\\nname\"");
}
