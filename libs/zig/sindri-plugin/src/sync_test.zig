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
