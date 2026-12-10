const std = @import("std");
const testing = std.testing;
const root = @import("root.zig");
const store = @import("store.zig");

const serde_sum = "4148590afebada386688f18773da617792bf2ef03ffc1e4cbd2b1d45b023e0ba";
const syn_sum = "4ae9ccbea3a7b0b09443036490c8f34a8b1b760fd345e5c0dae0aac718faea79";

const v4_lock =
    \\version = 4
    \\
    \\[[package]]
    \\name = "app"
    \\version = "0.1.0"
    \\dependencies = [
    \\ "serde",
    \\ "syn",
    \\]
    \\
    \\[[package]]
    \\name = "serde"
    \\version = "1.0.229"
    \\source = "registry+https://github.com/rust-lang/crates.io-index"
++ "\nchecksum = \"" ++ serde_sum ++ "\"\n" ++
    \\
    \\[[package]]
    \\name = "syn"
    \\version = "3.0.10"
    \\source = "sparse+https://index.crates.io/"
++ "\nchecksum = \"" ++ syn_sum ++ "\"\n";

const Lockfile = struct { path: []const u8, contents: []const u8 };

const Call = struct {
    protocol: i64 = 3,
    request: []const u8 = "store",
    lock: []const u8 = v4_lock,
    lockfiles: ?[]const Lockfile = null,
    round: i64 = 0,
};

fn send(a: std.mem.Allocator, c: Call) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    try jws.write(.{
        .protocol = c.protocol,
        .request = c.request,
        .store = "//:cargo-workspace",
        .lockfiles = c.lockfiles orelse &[_]Lockfile{.{ .path = "Cargo.lock", .contents = c.lock }},
        .platform = .{ .os = "linux", .arch = "x86_64" },
        .round = c.round,
    });
    return store.respond(a, out.written());
}

fn expectReply(c: Call, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(expected, try send(arena.allocator(), c));
}

const serde_archive = "{\"url\":\"https://static.crates.io/crates/serde/serde-1.0.229.crate\",\"sha256\":\"" ++ serde_sum ++ "\",\"format\":\"tar_gz\",\"strip_components\":1,\"normalize\":true,\"dest\":\"serde-1.0.229\"}";
const serde_file = "{\"path\":\"serde-1.0.229/.cargo-checksum.json\",\"contents\":\"{\\\"files\\\":{},\\\"package\\\":\\\"" ++ serde_sum ++ "\\\"}\"}";
const syn_archive = "{\"url\":\"https://static.crates.io/crates/syn/syn-3.0.10.crate\",\"sha256\":\"" ++ syn_sum ++ "\",\"format\":\"tar_gz\",\"strip_components\":1,\"normalize\":true,\"dest\":\"syn-3.0.10\"}";
const syn_file = "{\"path\":\"syn-3.0.10/.cargo-checksum.json\",\"contents\":\"{\\\"files\\\":{},\\\"package\\\":\\\"" ++ syn_sum ++ "\\\"}\"}";

test "a version 4 lock gives one archive and one checksum file per crates.io crate, skipping path packages" {
    try expectReply(.{}, "{\"protocol\":3,\"store\":{\"archives\":[" ++ serde_archive ++ "," ++ syn_archive ++ "],\"files\":[" ++ serde_file ++ "," ++ syn_file ++ "],\"check\":false}}");
}

test "a version 3 lock with the registry source gives the same layout" {
    const lock = "version = 3\n\n[[package]]\nname = \"serde\"\nversion = \"1.0.229\"\nsource = \"registry+https://github.com/rust-lang/crates.io-index\"\nchecksum = \"" ++ serde_sum ++ "\"\n";
    try expectReply(.{ .lock = lock }, "{\"protocol\":3,\"store\":{\"archives\":[" ++ serde_archive ++ "],\"files\":[" ++ serde_file ++ "],\"check\":false}}");
}

test "a lock with only path packages is an empty store" {
    try expectReply(.{ .lock = "version = 4\n\n[[package]]\nname = \"app\"\nversion = \"0.1.0\"\n" }, "{\"protocol\":3,\"store\":{\"archives\":[],\"files\":[],\"check\":false}}");
}

fn expectError(c: Call, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try std.json.parseFromSliceLeaky(struct { protocol: i64, @"error": []const u8 }, a, try send(a, c), .{});
    try testing.expectEqual(@as(i64, 3), parsed.protocol);
    try testing.expectEqualStrings(expected, parsed.@"error");
}

test "a git source is an error naming the crate" {
    try expectError(.{ .lock = "version = 4\n[[package]]\nname = \"gitdep\"\nversion = \"0.1.0\"\nsource = \"git+https://github.com/example/gitdep#abc\"\n" }, "Cargo.lock: crate gitdep 0.1.0 comes from git (git+https://github.com/example/gitdep#abc); git dependencies have no lockfile checksum, so Sindri cannot pin them (only crates.io crates are supported)");
}

test "a crates.io crate without a checksum is an error" {
    try expectError(.{ .lock = "version = 3\n[[package]]\nname = \"nosum\"\nversion = \"0.1.0\"\nsource = \"registry+https://github.com/rust-lang/crates.io-index\"\n" }, "Cargo.lock: crate nosum 0.1.0 has no checksum; run `cargo generate-lockfile` (or any `cargo` command without `--locked`) to add it");
}

test "a malformed lock is an error naming the line" {
    try expectError(.{ .lock = "version = 4\n[[package]]\nname = \"a\"\n= \"x\"\n" }, "Cargo.lock: line 4: expected a key");
    try expectError(.{ .lock = "version = 2\n" }, "Cargo.lock: lockfile version 2 is not supported (versions 3 and 4 are)");
}

test "a store given other than exactly one lock file is refused, naming those it was given" {
    try expectError(
        .{ .lockfiles = &.{ .{ .path = "Cargo.lock", .contents = v4_lock }, .{ .path = "tools/Cargo.lock", .contents = v4_lock } } },
        "store \"//:cargo-workspace\" takes exactly one lock file and was given 2: Cargo.lock, tools/Cargo.lock",
    );
    try expectError(.{ .lockfiles = &.{} }, "store \"//:cargo-workspace\" takes exactly one lock file and was given 0");
}

test "a request in another protocol, of another kind or for a later round is refused" {
    try expectError(.{ .protocol = 2 }, "unsupported store protocol 2");
    try expectError(.{ .request = "check" }, "unknown store request \"check\"");
    try expectError(.{ .round = 1 }, "unexpected store round 1: the crate store takes 1 round");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("{\"protocol\":3,\"error\":\"malformed store request: UnexpectedEndOfInput\"}", try store.respond(arena.allocator(), "{"));
}

test "sindri_plugin announces sync protocol 1 and store protocol 3" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("{\"protocol\":1,\"capabilities\":{\"sync\":2,\"store\":3}}", try root.plugin(arena.allocator(), "{\"protocol\":1,\"request\":\"plugin\"}"));
    try testing.expectEqualStrings("{\"protocol\":1,\"error\":\"unknown request\"}", try root.plugin(arena.allocator(), "{\"protocol\":1,\"request\":\"resolve\"}"));
}
