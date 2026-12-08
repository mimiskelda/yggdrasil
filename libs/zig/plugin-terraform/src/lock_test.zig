const std = @import("std");
const testing = std.testing;
const lock = @import("lock.zig");

const null_zh = "zh:0000000000000000000000000000000000000000000000000000000000000001";
const aws_zh = "zh:00000000000000000000000000000000000000000000000000000000000000aa";

fn summary(a: std.mem.Allocator, providers: []const lock.Provider) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (providers) |p| {
        var line: std.ArrayList(u8) = .empty;
        try line.print(a, "{s} {s} {s} {s} zh=", .{ p.host, p.namespace, p.type, p.version });
        for (p.zh, 0..) |z, i| try line.print(a, "{s}{s}", .{ if (i > 0) "," else "", z[62..] });
        try line.appendSlice(a, " h1=");
        for (p.h1, 0..) |h, i| try line.print(a, "{s}{s}", .{ if (i > 0) "," else "", h });
        try out.append(a, line.items);
    }
    return out.items;
}

fn expectProviders(src: []const u8, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var message: []const u8 = "";
    const providers = lock.parse(a, "infra/.terraform.lock.hcl", src, &message) catch |err| {
        std.debug.print("{s}\n", .{message});
        return err;
    };
    try testing.expectEqualDeep(expected, try summary(a, providers));
}

fn expectFailure(src: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var message: []const u8 = "";
    try testing.expectError(error.InvalidInput, lock.parse(arena.allocator(), "infra/.terraform.lock.hcl", src, &message));
    try testing.expectEqualStrings(expected, message);
}

test "a lock file with several providers" {
    try expectProviders(
        \\# This file is maintained automatically by "tofu init".
        \\# Manual edits may be lost in future updates.
        \\
        \\provider "registry.opentofu.org/hashicorp/aws" {
        \\  version     = "5.80.0"
        \\  constraints = "~> 5.0"
        \\  hashes = [
        \\    "h1:aws-darwin=",
        \\    "h1:aws-linux=",
    ++ "\n    \"" ++ aws_zh ++ "\",\n" ++
        \\  ]
        \\}
        \\
        \\provider "registry.terraform.io/hashicorp/null" {
        \\  version = "3.2.3"
        \\  hashes = [
    ++ "\n    \"h1:null=\", \"" ++ null_zh ++ "\",\n" ++
        \\  ]
        \\}
        \\
    , &.{
        "registry.opentofu.org hashicorp aws 5.80.0 zh=aa h1=h1:aws-darwin=,h1:aws-linux=",
        "registry.terraform.io hashicorp null 3.2.3 zh=01 h1=h1:null=",
    });
}

test "comments, unknown attributes and blocks, and a list without a trailing comma" {
    try expectProviders(
        \\/* header
        \\   comment */
        \\terraform { required_version = ">= 1.6" }
        \\provider "example.com/acme/thing" { // inline
        \\  # version = "0.0.1"
        \\  extra   = ["a", { b = 1 }]
        \\  nested "x" {
        \\    y = "}"
        \\  }
        \\  version = "1.0.0" /* trailing */
        \\  hashes  = ["h1:one=", "md5:ignored"]
        \\}
    , &.{
        "example.com acme thing 1.0.0 zh= h1=h1:one=",
    });
}

test "an empty lock has no providers" {
    try expectProviders("", &.{});
    try expectProviders("# nothing locked\n\n", &.{});
}

test "malformed locks fail with the path and line" {
    try expectFailure("provider \"registry.opentofu.org/hashicorp/null\" {\n  version = \"3.2.3\"\n", "infra/.terraform.lock.hcl:1: provider \"registry.opentofu.org/hashicorp/null\" block is not closed");
    try expectFailure("\nprovider \"hashicorp/null\" {\n}\n", "infra/.terraform.lock.hcl:2: invalid provider address \"hashicorp/null\": expected <host>/<namespace>/<type>");
    try expectFailure("provider \"example.com/../null\" {\n}\n", "infra/.terraform.lock.hcl:1: invalid provider address \"example.com/../null\": expected <host>/<namespace>/<type>");
    try expectFailure("provider \"example.com/a/b\" {\n  hashes = []\n}\n", "infra/.terraform.lock.hcl:1: provider \"example.com/a/b\" has no version");
    try expectFailure("provider \"example.com/a/b\" {\n  version = \"../1\"\n}\n", "infra/.terraform.lock.hcl:2: invalid version \"../1\" for provider \"example.com/a/b\"");
    try expectFailure("provider \"example.com/a/b\" {\n  version = \"1.0.0\"\n  hashes = [\n    \"zh:abc\",\n  ]\n}\n", "infra/.terraform.lock.hcl:4: invalid zh: hash \"zh:abc\" in provider \"example.com/a/b\": expected 64 lowercase hex digits");
    try expectFailure("provider \"example.com/a/b\" {\n  version = \"1.0.0\"\n  hashes = [\n    \"h1:x=\"\n    \"h1:y=\"\n  ]\n}\n", "infra/.terraform.lock.hcl:5: expected \",\" or \"]\" in the hashes of provider \"example.com/a/b\", found a string");
    try expectFailure("provider \"example.com/a/b\" {\n  version = \"1.0.0\n}\n", "infra/.terraform.lock.hcl:2: unterminated string");
    try expectFailure("provider \"example.com/a/b\" {\n  version = \"1\"\n}\nprovider \"example.com/a/b\" {\n  version = \"2\"\n}\n", "infra/.terraform.lock.hcl:4: provider \"example.com/a/b\" is locked twice");
    try expectFailure("\"stray\"\n", "infra/.terraform.lock.hcl:1: expected a provider block, found a string");
    try expectFailure("/* open\n\n", "infra/.terraform.lock.hcl:1: unterminated /* comment");
}
