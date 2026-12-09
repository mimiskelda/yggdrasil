const std = @import("std");
const testing = std.testing;
const go_mod = @import("go_mod.zig");
const go_work = @import("go_work.zig");

const full_mod =
    \\// leading comment
    \\module "example.com/app" // the module
    \\
    \\go 1.23
    \\toolchain go1.23.4
    \\godebug default=go1.21
    \\
    \\require (
    \\    golang.org/x/text v0.14.0 // indirect
    \\    `rsc.io/quote/v3` v3.1.0
    \\)
    \\
    \\exclude rsc.io/sampler v1.99.99
    \\replace (
    \\    example.com/lib => ../lib
    \\    example.com/old v1.0.0 => example.com/new v1.2.0
    \\)
    \\retract [v1.0.0, v1.0.5]
    \\tool example.com/app/cmd/gen
    \\ignore ./node_modules
    \\frobnicate on
    \\
;

test "go.mod: module, blocks, comments, quoted and raw strings, replaces" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var message: []const u8 = "";
    const mod = try go_mod.parse(a, "app/go.mod", full_mod, &message);
    try testing.expectEqualStrings("example.com/app", mod.module);
    try testing.expectEqual(@as(usize, 2), mod.replaces.len);
    try testing.expect(mod.replaces[0].local);
    try testing.expectEqualStrings("../lib", mod.replaces[0].new_path);
    try testing.expect(!mod.replaces[1].local);
    try testing.expectEqualStrings("v1.0.0", mod.replaces[1].old_version.?);
    try testing.expectEqualStrings("example.com/new", mod.replaces[1].new_path);
    try testing.expectEqualStrings("v1.2.0", mod.replaces[1].new_version.?);
}

fn fingerprint(a: std.mem.Allocator, contents: []const u8) ![]const u8 {
    var message: []const u8 = "";
    return (try go_mod.parse(a, "go.mod", contents, &message)).fingerprint;
}

test "go.mod fingerprint ignores require, exclude, replace, retract, comments and spacing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try fingerprint(a, full_mod);
    try testing.expectEqualStrings(base, try fingerprint(a,
        \\module example.com/app
        \\go    1.23 // changed comment
        \\toolchain go1.23.4
        \\godebug default=go1.21
        \\require golang.org/x/text v0.15.0
        \\replace example.com/lib => ../other
        \\retract v1.0.1
        \\tool example.com/app/cmd/gen
        \\ignore ./node_modules
        \\frobnicate on
    ));
    try testing.expect(!std.mem.eql(u8, base, try fingerprint(a, try std.mem.replaceOwned(u8, a, full_mod, "go 1.23", "go 1.24"))));
    try testing.expect(!std.mem.eql(u8, base, try fingerprint(a, try std.mem.replaceOwned(u8, a, full_mod, "frobnicate on", "frobnicate off"))));
    try testing.expect(!std.mem.eql(u8, base, try fingerprint(a, try std.mem.replaceOwned(u8, a, full_mod, "godebug default=go1.21", "godebug default=go1.22"))));
}

fn expectError(contents: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var message: []const u8 = "";
    try testing.expectError(error.InvalidInput, go_mod.parse(arena.allocator(), "svc/go.mod", contents, &message));
    try testing.expectEqualStrings(expected, message);
}

test "go.mod errors name the file and the line" {
    try expectError("module a\nrequire (\n  x v1\n", "svc/go.mod:2: require block is not closed");
    try expectError("module a\n\nrequire x\n", "svc/go.mod:3: malformed require: want \"require <module> <version>\"");
    try expectError("module a\nreplace x v1 y\n", "svc/go.mod:2: replace needs \"=>\": want \"replace <module> [<version>] => <module> <version>\" or \"=> <directory>\"");
    try expectError("module a\nreplace x => y\n", "svc/go.mod:2: replacement module y without a version must be a directory path starting with ./ or ../");
    try expectError("module a\nreplace x => ./y v1.0.0\n", "svc/go.mod:2: replacement directory ./y must not have a version");
    try expectError("module \"a\n", "svc/go.mod:1: unterminated quoted string");
    try expectError("module a\n)\n", "svc/go.mod:2: expected a directive, found )");
    try expectError("go 1.22\n", "svc/go.mod: no module directive");
    try expectError("module a\nmodule b\n", "svc/go.mod:2: repeated module directive");
}

test "go.work: uses, replaces and the fingerprint" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var message: []const u8 = "";
    const text =
        \\go 1.23
        \\
        \\use (
        \\    ./app // the app
        \\    "./libs/greet"
        \\)
        \\use .
        \\replace example.com/x => ./vendored/x
        \\
    ;
    const work = try go_work.parse(a, "go.work", text, &message);
    try testing.expectEqual(@as(usize, 3), work.uses.len);
    try testing.expectEqualStrings("./app", work.uses[0].dir);
    try testing.expectEqualStrings("./libs/greet", work.uses[1].dir);
    try testing.expectEqualStrings(".", work.uses[2].dir);
    try testing.expectEqual(@as(usize, 7), work.uses[2].line);
    try testing.expect(work.replaces[0].local);

    const moved = try go_work.parse(a, "go.work", "go 1.23\nuse ./app\n", &message);
    try testing.expectEqualStrings(work.fingerprint, moved.fingerprint);
    const bumped = try go_work.parse(a, "go.work", "go 1.24\nuse ./app\n", &message);
    try testing.expect(!std.mem.eql(u8, work.fingerprint, bumped.fingerprint));

    try testing.expectError(error.InvalidInput, go_work.parse(a, "go.work", "go 1.23\nuse ./a ./b\n", &message));
    try testing.expectEqualStrings("go.work:2: malformed use: want \"use <directory>\"", message);
}
