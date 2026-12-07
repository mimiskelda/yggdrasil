const std = @import("std");
const testing = std.testing;
const root = @import("root.zig");
const resolve = @import("resolve.zig");

const File = resolve.File;

fn sorted(a: std.mem.Allocator, unsorted: []const File) ![]const File {
    const files = try a.dupe(File, unsorted);
    std.mem.sort(File, files, {}, struct {
        fn lt(_: void, x: File, y: File) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.lt);
    return files;
}

fn run(a: std.mem.Allocator, unsorted: []const File) ![]const resolve.Package {
    var message: []const u8 = "";
    return resolve.resolve(a, try sorted(a, unsorted), &message);
}

fn summary(a: std.mem.Allocator, packages: []const resolve.Package) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (packages) |p| {
        var line: std.ArrayList(u8) = .empty;
        try line.print(a, "{s} {s}:{s} globs=", .{ p.rule, p.dir, p.name });
        for (p.globs, 0..) |g, i| try line.print(a, "{s}{s}", .{ if (i > 0) "," else "", g });
        try line.appendSlice(a, " files=");
        for (p.files, 0..) |f, i| try line.print(a, "{s}{s}", .{ if (i > 0) "," else "", f });
        try line.appendSlice(a, " deps=");
        for (p.deps, 0..) |d, i| try line.print(a, "{s}{s}:{s}", .{ if (i > 0) "," else "", d.target.dir, d.target.name });
        try out.append(a, line.items);
    }
    return out.items;
}

fn expectSummary(files: []const File, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualDeep(expected, try summary(a, try run(a, files)));
}

fn expectFailure(files: []const File, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var message: []const u8 = "";
    try testing.expectError(error.InvalidInput, resolve.resolve(a, try sorted(a, files), &message));
    try testing.expectEqualStrings(expected, message);
}

test "one target per module directory, with deps on local modules" {
    try expectSummary(&.{
        .{ .path = "infra/live/main.tf", .contents = "module \"net\" {\n  source = \"../modules/network\"\n}\nmodule \"dns\" {\n  source = \"../modules/dns/\"\n}\n" },
        .{ .path = "infra/live/outputs.tf", .contents = "output \"x\" { value = module.net.id }\n" },
        .{ .path = "infra/live/versions.tofu", .contents = "terraform {}\n" },
        .{ .path = "infra/modules/network/main.tf", .contents = "module \"subnet\" {\n  source = \"./subnet\"\n}\n" },
        .{ .path = "infra/modules/network/subnet/main.tf.json", .contents = "{\"resource\": {}}" },
        .{ .path = "infra/modules/dns/main.tf", .contents = "module \"remote\" {\n  source = \"example/dns/null\"\n}\n" },
    }, &.{
        "terraform_module infra/live:live globs=*.tf,*.tofu files=main.tf,outputs.tf,versions.tofu deps=infra/modules/dns:dns,infra/modules/network:network",
        "terraform_module infra/modules/dns:dns globs=*.tf files=main.tf deps=",
        "terraform_module infra/modules/network:network globs=*.tf files=main.tf deps=infra/modules/network/subnet:subnet",
        "terraform_module infra/modules/network/subnet:subnet globs=*.tf.json files=main.tf.json deps=",
    });
}

test "remote, missing, self and out-of-workspace sources add no dep" {
    try expectSummary(&.{
        .{ .path = "a/main.tf", .contents =
        \\module "registry" { source = "hashicorp/consul/aws" }
        \\module "git" { source = "git::https://example.com/m.git" }
        \\module "github" { source = "github.com/example/m" }
        \\module "http" { source = "https://example.com/m.zip" }
        \\module "s3" { source = "s3::https://example.com/m.zip" }
        \\module "absolute" { source = "/abs/b" }
        \\module "self" { source = "./" }
        \\module "same" { source = "../a" }
        \\module "missing" { source = "../nothing" }
        \\module "no-files" { source = "./docs" }
        \\module "outside" { source = "../../b" }
        \\module "computed" { source = "../${var.b}" }
        },
        .{ .path = "a/docs/README.md", .contents = "" },
        .{ .path = "b/main.tf", .contents = "" },
    }, &.{
        "terraform_module a:a globs=*.tf files=main.tf deps=",
        "terraform_module b:b globs=*.tf files=main.tf deps=",
    });
}

test "a module at the workspace root" {
    try expectSummary(&.{
        .{ .path = "main.tf", .contents = "module \"m\" { source = \"./modules/m\" }\n" },
        .{ .path = "modules/m/main.tf", .contents = "module \"up\" { source = \"../..\" }\n" },
    }, &.{
        "terraform_module :root globs=*.tf files=main.tf deps=modules/m:m",
        "terraform_module modules/m:m globs=*.tf files=main.tf deps=:root",
    });
}

test "a BUILD.kdl names the target" {
    try expectSummary(&.{
        .{ .path = "app/BUILD.kdl", .contents = "genrule \"app\" {}\nterraform_module \"stack\" {}\n" },
        .{ .path = "app/main.tf", .contents = "module \"m\" { source = \"../m\" }\n" },
        .{ .path = "m/BUILD.kdl", .contents = "terraform_module \"other\" {}\nterraform_module \"m\" {}\n" },
        .{ .path = "m/main.tf", .contents = "" },
        .{ .path = "n/BUILD.kdl", .contents = "genrule \"x\" {}\n" },
        .{ .path = "n/main.tf", .contents = "" },
    }, &.{
        "terraform_module app:stack globs=*.tf files=main.tf deps=m:m",
        "terraform_module m:m globs=*.tf files=main.tf deps=",
        "terraform_module n:n globs=*.tf files=main.tf deps=",
    });
}

test "a directory of only BUILD.kdl or other files is not a module" {
    try expectSummary(&.{
        .{ .path = "x/BUILD.kdl", .contents = "terraform_module \"x\" {}\n" },
        .{ .path = "x/terraform.tfvars", .contents = "" },
        .{ .path = "y/.tf", .contents = "" },
    }, &.{});
}

test "errors name the file" {
    try expectFailure(&.{.{ .path = "a/main.tf.json", .contents = "{" }}, "a/main.tf.json: not valid JSON");
    try expectFailure(&.{ .{ .path = "a/BUILD.kdl", .contents = "x {" }, .{ .path = "a/main.tf", .contents = "" } }, "a/BUILD.kdl: not valid KDL");
}

test "localModule" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("a/b", (try resolve.localModule(a, "a", "./b")).?);
    try testing.expectEqualStrings("c", (try resolve.localModule(a, "a/b", "../../c/./")).?);
    try testing.expectEqualStrings("", (try resolve.localModule(a, "a", "../")).?);
    try testing.expectEqual(@as(?[]const u8, null), try resolve.localModule(a, "a", "../../x"));
    try testing.expectEqual(@as(?[]const u8, null), try resolve.localModule(a, "a", "b"));
    try testing.expectEqual(@as(?[]const u8, null), try resolve.localModule(a, "a", ".."));
}

test "respond: the files and resolve requests" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        \\{"protocol":1,"files":["**/BUILD.kdl","**/*.tf","**/*.tofu","**/*.tf.json","**/*.tofu.json"]}
    , try root.respond(a, "{\"protocol\":1,\"request\":\"files\"}"));
    try testing.expectEqualStrings(
        \\{"protocol":1,"packages":[{"dir":"a","targets":[{"rule":"terraform_module","name":"a","srcs":[],"globs":["*.tf"],"files":["main.tf"],"provides":[],"deps":[{"dir":"b","name":"b"}]}]},{"dir":"b","targets":[{"rule":"terraform_module","name":"b","srcs":[],"globs":["*.tf"],"files":["main.tf"],"provides":[],"deps":[]}]}]}
    , try root.respond(a,
        \\{"protocol":1,"request":"resolve","files":[{"path":"a/main.tf","contents":"module \"b\" {\n source = \"../b\"\n}\n"},{"path":"b/main.tf","contents":""}]}
    ));
    try testing.expectEqualStrings(
        \\{"error":"unsupported protocol"}
    , try root.respond(a, "{\"protocol\":2,\"request\":\"files\"}"));
}
