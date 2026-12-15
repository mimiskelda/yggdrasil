const std = @import("std");
const sync = @import("sync.zig");

test "Skips.has matches the rule and a directory glob, and a trailing ** covers the directory itself" {
    const skips: sync.Skips = .{ .list = &.{
        .{ .rule = "terraform_destroy", .in = &.{"**"} },
        .{ .rule = "terraform_apply", .in = &.{ "infra/modules/**", "legacy" } },
    } };
    try std.testing.expect(skips.has("terraform_destroy", ""));
    try std.testing.expect(skips.has("terraform_destroy", "infra/live"));
    try std.testing.expect(skips.has("terraform_apply", "infra/modules"));
    try std.testing.expect(skips.has("terraform_apply", "infra/modules/net"));
    try std.testing.expect(skips.has("terraform_apply", "legacy"));
    try std.testing.expect(!skips.has("terraform_apply", "legacy/sub"));
    try std.testing.expect(!skips.has("terraform_apply", "infra/live"));
    try std.testing.expect(!skips.has("terraform_plan", "infra/modules"));
    try std.testing.expect(!(sync.Skips{}).has("terraform_apply", ""));
}

test "declare answers with the protocol, the file globs, the rules and the options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const got = try sync.declare(arena.allocator(), .{
        .files = &.{"**/*.tf"},
        .rules = &.{
            .{ .rule = "terraform_module", .kind = .required, .when = "every module" },
            .{ .rule = "terraform_apply", .kind = .default, .name = "apply", .when = "a root module" },
        },
        .options = &.{.{ .name = "mode", .type = .string, .about = "how" }},
    });
    try std.testing.expectEqualStrings(
        "{\"protocol\":3,\"files\":[\"**/*.tf\"],\"rules\":[{\"rule\":\"terraform_module\",\"kind\":\"required\",\"when\":\"every module\"},{\"rule\":\"terraform_apply\",\"kind\":\"default\",\"name\":\"apply\",\"when\":\"a root module\"}],\"options\":[{\"name\":\"mode\",\"type\":\"string\",\"about\":\"how\"}]}",
        got,
    );
}

test "declare lists the path globs only when the plugin asks for paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const got = try sync.declare(arena.allocator(), .{ .files = &.{"**/*.go"}, .paths = &.{"**"}, .rules = &.{} });
    try std.testing.expectEqualStrings("{\"protocol\":3,\"files\":[\"**/*.go\"],\"paths\":[\"**\"],\"rules\":[],\"options\":[]}", got);
}

test "a resolve request's skip list parses into Skips" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Request = struct { skip: []const sync.Skip = &.{} };
    const request = try std.json.parseFromSliceLeaky(Request, arena.allocator(), "{\"skip\":[{\"rule\":\"go_vet\",\"in\":[\"libs/**\"]}],\"other\":1}", .{ .ignore_unknown_fields = true });
    const skips: sync.Skips = .{ .list = request.skip };
    try std.testing.expect(skips.has("go_vet", "libs/a"));
    try std.testing.expect(!skips.has("go_vet", "apps/a"));
}

test "packages groups consecutive targets by directory and writes files and attrs only when set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const got = try sync.packages(arena.allocator(), &.{
        .{ .dir = "", .rule = "cargo_workspace", .name = "ws", .srcs = &.{"Cargo.toml"}, .files = &.{} },
        .{ .dir = "infra", .rule = "terraform_module", .name = "infra", .globs = &.{"*.tf"}, .files = &.{"main.tf"}, .provides = &.{"infra"}, .deps = &.{ .{ .import = "pkg" }, .{ .target = .{ .dir = "", .name = "ws" } } } },
        .{ .dir = "infra", .rule = "terraform_validate", .name = "validate", .attrs = &.{.{ .key = "modules", .value = "vendor" }} },
    });
    try std.testing.expectEqualStrings(
        "{\"protocol\":3,\"packages\":[" ++
            "{\"dir\":\"\",\"targets\":[{\"rule\":\"cargo_workspace\",\"name\":\"ws\",\"srcs\":[\"Cargo.toml\"],\"globs\":[],\"files\":[],\"provides\":[],\"deps\":[]}]}," ++
            "{\"dir\":\"infra\",\"targets\":[" ++
            "{\"rule\":\"terraform_module\",\"name\":\"infra\",\"srcs\":[],\"globs\":[\"*.tf\"],\"files\":[\"main.tf\"],\"provides\":[\"infra\"],\"deps\":[{\"import\":\"pkg\"},{\"dir\":\"\",\"name\":\"ws\"}]}," ++
            "{\"rule\":\"terraform_validate\",\"name\":\"validate\",\"srcs\":[],\"globs\":[],\"provides\":[],\"deps\":[],\"attrs\":{\"modules\":\"vendor\"}}" ++
            "]}]}",
        got,
    );
}

test "packages answers an empty resolve with no packages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("{\"protocol\":3,\"packages\":[]}", try sync.packages(arena.allocator(), &.{}));
}

const TestFile = struct { path: []const u8 };

fn resolveTest(a: std.mem.Allocator, input: sync.Input(TestFile), message: *[]const u8) sync.Error![]const sync.Target {
    if (input.files.len == 0) {
        message.* = "no files";
        return error.InvalidInput;
    }
    const targets = try a.alloc(sync.Target, input.files.len);
    for (input.files, targets) |f, *t| t.* = .{
        .dir = if (input.skips.has("lib", f.path)) "skipped" else f.path,
        .rule = "lib",
        .name = if (input.paths) |p| p[0] else "none",
    };
    return targets;
}

fn respondTest(a: std.mem.Allocator, input: []const u8) ![]const u8 {
    return sync.respond(a, input, TestFile, .{ .files = &.{"*.x"}, .rules = &.{} }, resolveTest);
}

test "respond declares, resolves files, paths and skips, and answers every failure in the sync envelope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { input: []const u8, want: []const u8 }{
        .{ .input = "{\"protocol\":3,\"request\":\"declare\"}", .want = "{\"protocol\":3,\"files\":[\"*.x\"],\"rules\":[],\"options\":[]}" },
        .{
            .input = "{\"protocol\":3,\"request\":\"resolve\",\"files\":[{\"path\":\"a\"},{\"path\":\"b\"}],\"paths\":[\"p\"],\"skip\":[{\"rule\":\"lib\",\"in\":[\"b\"]}],\"other\":1}",
            .want = "{\"protocol\":3,\"packages\":[{\"dir\":\"a\",\"targets\":[{\"rule\":\"lib\",\"name\":\"p\",\"srcs\":[],\"globs\":[],\"provides\":[],\"deps\":[]}]},{\"dir\":\"skipped\",\"targets\":[{\"rule\":\"lib\",\"name\":\"p\",\"srcs\":[],\"globs\":[],\"provides\":[],\"deps\":[]}]}]}",
        },
        .{ .input = "{\"protocol\":3,\"request\":\"resolve\"}", .want = "{\"protocol\":3,\"error\":\"no files\"}" },
        .{ .input = "{\"protocol\":1,\"request\":\"files\"}", .want = "{\"protocol\":3,\"error\":\"unsupported sync protocol 1\"}" },
        .{ .input = "{\"protocol\":3,\"request\":\"files\"}", .want = "{\"protocol\":3,\"error\":\"unknown request\"}" },
        .{ .input = "{", .want = "{\"protocol\":3,\"error\":\"malformed sync request\"}" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.want, try respondTest(a, case.input));
}
