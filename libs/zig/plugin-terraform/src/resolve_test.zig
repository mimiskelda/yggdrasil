const std = @import("std");
const testing = std.testing;
const root = @import("root.zig");
const resolve = @import("resolve.zig");

const File = resolve.File;
const Skips = @import("sindri_plugin").sync.Skips;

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
    return runWith(a, unsorted, .{});
}

fn runWith(a: std.mem.Allocator, unsorted: []const File, skips: Skips) ![]const resolve.Package {
    var message: []const u8 = "";
    return resolve.resolve(a, try sorted(a, unsorted), skips, &message);
}

fn summary(a: std.mem.Allocator, packages: []const resolve.Package) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (packages) |p| {
        if (!std.mem.eql(u8, p.rule, resolve.rule)) continue;
        var line: std.ArrayList(u8) = .empty;
        try line.print(a, "{s} {s}:{s} globs=", .{ p.rule, p.dir, p.name });
        for (p.globs, 0..) |g, i| try line.print(a, "{s}{s}", .{ if (i > 0) "," else "", g });
        try line.appendSlice(a, " files=");
        for (p.files.?, 0..) |f, i| try line.print(a, "{s}{s}", .{ if (i > 0) "," else "", f });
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

fn expectTargets(files: []const File, expected: []const []const u8) !void {
    return expectResolved(files, .{}, expected);
}

fn expectSkipping(files: []const File, skips: Skips, expected: []const []const u8) !void {
    return expectResolved(files, skips, expected);
}

fn expectResolved(files: []const File, skips: Skips, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList([]const u8) = .empty;
    for (try runWith(a, files, skips)) |p| {
        if (std.mem.eql(u8, p.rule, resolve.rule)) continue;
        try testing.expect(p.srcs.len == 0 and p.deps.len == 1);
        const d = p.deps[0].target;
        try testing.expectEqualStrings(p.dir, d.dir);
        var line: std.ArrayList(u8) = .empty;
        try line.print(a, "{s}:{s} {s} -> :{s}", .{ p.dir, p.name, p.rule, d.name });
        for (p.attrs) |attr| try line.print(a, " {s}={s}", .{ attr.key, attr.value });
        if (p.globs.len > 0) try line.print(a, " globs={s}", .{try std.mem.join(a, ",", p.globs)});
        if (p.files) |owned| try line.print(a, " files={s}", .{try std.mem.join(a, ",", owned)});
        try out.append(a, line.items);
    }
    try testing.expectEqualDeep(expected, out.items);
}

fn expectFailure(files: []const File, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var message: []const u8 = "";
    try testing.expectError(error.InvalidInput, resolve.resolve(a, try sorted(a, files), .{}, &message));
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

test "a module's lock file is in its srcs and files; a lock outside a module is not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packages = try run(a, &.{
        .{ .path = "live/.terraform.lock.hcl", .contents = "provider \"registry.opentofu.org/hashicorp/aws\" {}\n" },
        .{ .path = "live/main.tf", .contents = "module \"m\" { source = \"../m\" }\n" },
        .{ .path = "m/main.tf", .contents = "" },
        .{ .path = "stray/.terraform.lock.hcl", .contents = "" },
    });
    try testing.expectEqualDeep(&[_][]const u8{
        "terraform_module live:live globs=*.tf files=.terraform.lock.hcl,main.tf deps=m:m",
        "terraform_module m:m globs=*.tf files=main.tf deps=",
    }, try summary(a, packages));
    for (packages) |p| {
        const want: []const []const u8 = if (std.mem.eql(u8, p.rule, resolve.rule) and std.mem.eql(u8, p.dir, "live")) &.{".terraform.lock.hcl"} else &.{};
        try testing.expectEqualDeep(want, p.srcs);
    }
}

test "errors name the file" {
    try expectFailure(&.{.{ .path = "a/main.tf.json", .contents = "{" }}, "a/main.tf.json: not valid JSON");
    try expectFailure(&.{ .{ .path = "a/BUILD.kdl", .contents = "x {" }, .{ .path = "a/main.tf", .contents = "" } }, "a/BUILD.kdl: not valid KDL");
}

test "every module gets fmt-check, fmt and validate, and a module no other module calls gets plan and apply" {
    try expectTargets(&.{
        .{ .path = "infra/live/main.tf", .contents = "module \"net\" {\n  source = \"../modules/network\"\n}\n" },
        .{ .path = "infra/modules/network/main.tf", .contents = "resource \"terraform_data\" \"n\" {}\ndata \"terraform_remote_state\" \"s\" {}\n" },
    }, &.{
        "infra/live:fmt-check terraform_fmt_check -> :live",
        "infra/live:fmt terraform_fmt -> :live",
        "infra/live:validate terraform_validate -> :live",
        "infra/live:plan terraform_plan -> :live",
        "infra/live:apply terraform_apply -> :live",
        "infra/live:destroy terraform_destroy -> :live",
        "infra/modules/network:fmt-check terraform_fmt_check -> :network",
        "infra/modules/network:fmt terraform_fmt -> :network",
        "infra/modules/network:validate terraform_validate -> :network",
    });
}

test "validate only for modules that, with the local modules they call, need nothing downloaded" {
    try expectTargets(&.{
        .{ .path = "aws/main.tf", .contents = "resource \"aws_s3_bucket\" \"b\" {}\n" },
        .{ .path = "uses-aws/main.tf", .contents = "module \"a\" { source = \"../aws\" }\n" },
        .{ .path = "registry/main.tf", .contents = "module \"vpc\" { source = \"example/vpc/aws\" }\n" },
        .{ .path = "outside/main.tf", .contents = "module \"x\" { source = \"../../x\" }\n" },
        .{ .path = "json/main.tf.json", .contents = "{\"provider\": {\"google\": {}}}" },
        .{ .path = "loop-a/main.tf", .contents = "module \"b\" { source = \"../loop-b\" }\n" },
        .{ .path = "loop-b/main.tf", .contents = "module \"a\" { source = \"../loop-a\" }\n" },
        .{ .path = "builtin/main.tf", .contents = "terraform {\n  required_providers {\n    terraform = { source = \"terraform.io/builtin/terraform\" }\n  }\n}\n" },
    }, &.{
        "aws:fmt-check terraform_fmt_check -> :aws",
        "aws:fmt terraform_fmt -> :aws",
        "builtin:fmt-check terraform_fmt_check -> :builtin",
        "builtin:fmt terraform_fmt -> :builtin",
        "builtin:validate terraform_validate -> :builtin",
        "builtin:plan terraform_plan -> :builtin",
        "builtin:apply terraform_apply -> :builtin",
        "builtin:destroy terraform_destroy -> :builtin",
        "json:fmt-check terraform_fmt_check -> :json",
        "json:fmt terraform_fmt -> :json",
        "json:plan terraform_plan -> :json",
        "json:apply terraform_apply -> :json",
        "json:destroy terraform_destroy -> :json",
        "loop-a:fmt-check terraform_fmt_check -> :loop-a",
        "loop-a:fmt terraform_fmt -> :loop-a",
        "loop-b:fmt-check terraform_fmt_check -> :loop-b",
        "loop-b:fmt terraform_fmt -> :loop-b",
        "outside:fmt-check terraform_fmt_check -> :outside",
        "outside:fmt terraform_fmt -> :outside",
        "outside:plan terraform_plan -> :outside",
        "outside:apply terraform_apply -> :outside",
        "outside:destroy terraform_destroy -> :outside",
        "registry:fmt-check terraform_fmt_check -> :registry",
        "registry:fmt terraform_fmt -> :registry",
        "registry:plan terraform_plan -> :registry",
        "registry:apply terraform_apply -> :registry",
        "registry:destroy terraform_destroy -> :registry",
        "registry:modules-vendor terraform_modules_vendor -> :registry",
        "uses-aws:fmt-check terraform_fmt_check -> :uses-aws",
        "uses-aws:fmt terraform_fmt -> :uses-aws",
        "uses-aws:plan terraform_plan -> :uses-aws",
        "uses-aws:apply terraform_apply -> :uses-aws",
        "uses-aws:destroy terraform_destroy -> :uses-aws",
    });
}

test "validate for a module needing downloaded providers only when it has its own lock file" {
    try expectTargets(&.{
        .{ .path = "live/.terraform.lock.hcl", .contents = "" },
        .{ .path = "live/main.tf", .contents = "module \"net\" { source = \"../net\" }\nresource \"aws_s3_bucket\" \"b\" {}\n" },
        .{ .path = "net/main.tf", .contents = "resource \"aws_vpc\" \"v\" {}\n" },
        .{ .path = "unpinned/main.tf", .contents = "resource \"aws_vpc\" \"v\" {}\n" },
        .{ .path = "remote/main.tf", .contents = "module \"vpc\" { source = \"example/vpc/aws\" }\n" },
        .{ .path = "via-remote/main.tf", .contents = "module \"r\" { source = \"../remote\" }\n" },
        .{ .path = "loop-a/main.tf", .contents = "module \"b\" { source = \"../loop-b\" }\nresource \"aws_vpc\" \"v\" {}\n" },
        .{ .path = "loop-b/main.tf", .contents = "module \"a\" { source = \"../loop-a\" }\n" },
        .{ .path = "plain/main.tf", .contents = "" },
        .{ .path = "main.tf", .contents = "provider \"google\" {}\n" },
        .{ .path = ".terraform.lock.hcl", .contents = "" },
        .{ .path = "remote/.terraform.lock.hcl", .contents = "" },
        .{ .path = "via-remote/.terraform.lock.hcl", .contents = "" },
        .{ .path = "loop-a/.terraform.lock.hcl", .contents = "" },
        .{ .path = "plain/.terraform.lock.hcl", .contents = "" },
        .{ .path = "unpinned/sub/.terraform.lock.hcl", .contents = "" },
    }, &.{
        ":fmt-check terraform_fmt_check -> :root",
        ":fmt terraform_fmt -> :root",
        ":validate terraform_validate -> :root",
        ":plan terraform_plan -> :root",
        ":apply terraform_apply -> :root",
        ":destroy terraform_destroy -> :root",
        "live:fmt-check terraform_fmt_check -> :live",
        "live:fmt terraform_fmt -> :live",
        "live:validate terraform_validate -> :live",
        "live:plan terraform_plan -> :live",
        "live:apply terraform_apply -> :live",
        "live:destroy terraform_destroy -> :live",
        "loop-a:fmt-check terraform_fmt_check -> :loop-a",
        "loop-a:fmt terraform_fmt -> :loop-a",
        "loop-b:fmt-check terraform_fmt_check -> :loop-b",
        "loop-b:fmt terraform_fmt -> :loop-b",
        "net:fmt-check terraform_fmt_check -> :net",
        "net:fmt terraform_fmt -> :net",
        "plain:fmt-check terraform_fmt_check -> :plain",
        "plain:fmt terraform_fmt -> :plain",
        "plain:validate terraform_validate -> :plain",
        "plain:plan terraform_plan -> :plain",
        "plain:apply terraform_apply -> :plain",
        "plain:destroy terraform_destroy -> :plain",
        "remote:fmt-check terraform_fmt_check -> :remote",
        "remote:fmt terraform_fmt -> :remote",
        "unpinned:fmt-check terraform_fmt_check -> :unpinned",
        "unpinned:fmt terraform_fmt -> :unpinned",
        "unpinned:plan terraform_plan -> :unpinned",
        "unpinned:apply terraform_apply -> :unpinned",
        "unpinned:destroy terraform_destroy -> :unpinned",
        "via-remote:fmt-check terraform_fmt_check -> :via-remote",
        "via-remote:fmt terraform_fmt -> :via-remote",
        "via-remote:plan terraform_plan -> :via-remote",
        "via-remote:apply terraform_apply -> :via-remote",
        "via-remote:destroy terraform_destroy -> :via-remote",
        "via-remote:modules-vendor terraform_modules_vendor -> :via-remote",
    });
}

test "an existing validate is returned for a module needing providers that has no lock file" {
    try expectTargets(&.{
        .{ .path = "a/BUILD.kdl", .contents = "terraform_module \"a\" {}\nterraform_validate \"check\" {}\n" },
        .{ .path = "a/main.tf", .contents = "resource \"aws_vpc\" \"v\" {}\n" },
    }, &.{
        "a:fmt-check terraform_fmt_check -> :a",
        "a:fmt terraform_fmt -> :a",
        "a:check terraform_validate -> :a",
        "a:plan terraform_plan -> :a",
        "a:apply terraform_apply -> :a",
        "a:destroy terraform_destroy -> :a",
    });
}

test "an example that calls its module is a root, and the module is not" {
    try expectTargets(&.{
        .{ .path = "vpc/main.tf", .contents = "" },
        .{ .path = "vpc/examples/basic/main.tf", .contents = "module \"vpc\" { source = \"../..\" }\n" },
    }, &.{
        "vpc:fmt-check terraform_fmt_check -> :vpc",
        "vpc:fmt terraform_fmt -> :vpc",
        "vpc:validate terraform_validate -> :vpc",
        "vpc/examples/basic:fmt-check terraform_fmt_check -> :basic",
        "vpc/examples/basic:fmt terraform_fmt -> :basic",
        "vpc/examples/basic:validate terraform_validate -> :basic",
        "vpc/examples/basic:plan terraform_plan -> :basic",
        "vpc/examples/basic:apply terraform_apply -> :basic",
        "vpc/examples/basic:destroy terraform_destroy -> :basic",
    });
}

test "a called module keeps a hand-written plan, and gets no apply" {
    try expectTargets(&.{
        .{ .path = "live/main.tf", .contents = "module \"shared\" { source = \"../shared\" }\n" },
        .{ .path = "shared/BUILD.kdl", .contents = "terraform_module \"shared\" {}\nterraform_plan \"plan\" {}\n" },
        .{ .path = "shared/main.tf", .contents = "" },
    }, &.{
        "live:fmt-check terraform_fmt_check -> :live",
        "live:fmt terraform_fmt -> :live",
        "live:validate terraform_validate -> :live",
        "live:plan terraform_plan -> :live",
        "live:apply terraform_apply -> :live",
        "live:destroy terraform_destroy -> :live",
        "shared:fmt-check terraform_fmt_check -> :shared",
        "shared:fmt terraform_fmt -> :shared",
        "shared:validate terraform_validate -> :shared",
        "shared:plan terraform_plan -> :shared",
    });
}

test "a root gets plan, apply and destroy whenever they are missing, next to its other targets" {
    try expectTargets(&.{
        .{ .path = "kept/BUILD.kdl", .contents = "terraform_module \"kept\" {}\nterraform_fmt_check \"fmt-check\" { deps \":kept\" }\nterraform_plan \"plan\" { deps \":kept\" }\n" },
        .{ .path = "kept/main.tf", .contents = "" },
        .{ .path = "destroy-only/BUILD.kdl", .contents = "terraform_destroy \"teardown\" { deps \":destroy-only\" }\n" },
        .{ .path = "destroy-only/main.tf", .contents = "" },
    }, &.{
        "destroy-only:fmt-check terraform_fmt_check -> :destroy-only",
        "destroy-only:fmt terraform_fmt -> :destroy-only",
        "destroy-only:validate terraform_validate -> :destroy-only",
        "destroy-only:plan terraform_plan -> :destroy-only",
        "destroy-only:apply terraform_apply -> :destroy-only",
        "destroy-only:teardown terraform_destroy -> :destroy-only",
        "kept:fmt-check terraform_fmt_check -> :kept",
        "kept:fmt terraform_fmt -> :kept",
        "kept:validate terraform_validate -> :kept",
        "kept:plan terraform_plan -> :kept",
        "kept:apply terraform_apply -> :kept",
        "kept:destroy terraform_destroy -> :kept",
    });
}

test "a module that becomes a root gets plan, apply and destroy" {
    try expectTargets(&.{
        .{ .path = "shared/BUILD.kdl", .contents = "terraform_module \"shared\" {}\nterraform_fmt_check \"fmt-check\" { deps \":shared\" }\nterraform_fmt \"fmt\" { deps \":shared\" }\nterraform_validate \"validate\" { deps \":shared\" }\n" },
        .{ .path = "shared/main.tf", .contents = "" },
    }, &.{
        "shared:fmt-check terraform_fmt_check -> :shared",
        "shared:fmt terraform_fmt -> :shared",
        "shared:validate terraform_validate -> :shared",
        "shared:plan terraform_plan -> :shared",
        "shared:apply terraform_apply -> :shared",
        "shared:destroy terraform_destroy -> :shared",
    });
}

test "a hand-written target of a kind keeps its name, and a name another target holds is not created" {
    try expectTargets(&.{
        .{ .path = "a/BUILD.kdl", .contents = "terraform_module \"stack\" {}\ngenrule \"fmt\" {}\nterraform_plan \"preview\" {}\nterraform_validate \"other\" {}\nterraform_validate \"validate\" {}\n" },
        .{ .path = "a/main.tf", .contents = "resource \"aws_vpc\" \"v\" {}\n" },
        .{ .path = "plan/main.tf", .contents = "" },
    }, &.{
        "a:fmt-check terraform_fmt_check -> :stack",
        "a:validate terraform_validate -> :stack",
        "a:preview terraform_plan -> :stack",
        "a:apply terraform_apply -> :stack",
        "a:destroy terraform_destroy -> :stack",
        "plan:fmt-check terraform_fmt_check -> :plan",
        "plan:fmt terraform_fmt -> :plan",
        "plan:validate terraform_validate -> :plan",
        "plan:apply terraform_apply -> :plan",
        "plan:destroy terraform_destroy -> :plan",
    });
}

test "a root whose module calls a remote module gets modules-vendor and no validate until it is vendored" {
    try expectTargets(&.{
        .{ .path = "live/main.tf", .contents = "module \"vpc\" { source = \"example/vpc/aws\" }\n" },
    }, &.{
        "live:fmt-check terraform_fmt_check -> :live",
        "live:fmt terraform_fmt -> :live",
        "live:plan terraform_plan -> :live",
        "live:apply terraform_apply -> :live",
        "live:destroy terraform_destroy -> :live",
        "live:modules-vendor terraform_modules_vendor -> :live",
    });
}

test "a vendored module gets validate with modules, and its manifest and tree in srcs" {
    const files = [_]File{
        .{ .path = "live/.terraform.lock.hcl", .contents = "" },
        .{ .path = "live/main.tf", .contents = "module \"vpc\" { source = \"example/vpc/aws\" }\n" },
        .{ .path = "live/terraform_modules/modules.json", .contents = "{\"Modules\":[]}" },
        .{ .path = "live/terraform_modules/vpc/main.tf", .contents = "" },
    };
    try expectSummary(&files, &.{
        "terraform_module live:live globs=*.tf,terraform_modules/** files=.terraform.lock.hcl,main.tf,terraform_modules/modules.json deps=",
    });
    try expectTargets(&files, &.{
        "live:fmt-check terraform_fmt_check -> :live",
        "live:fmt terraform_fmt -> :live",
        "live:validate terraform_validate -> :live modules=terraform_modules",
        "live:plan terraform_plan -> :live",
        "live:apply terraform_apply -> :live",
        "live:destroy terraform_destroy -> :live",
        "live:modules-vendor terraform_modules_vendor -> :live",
    });
}

test "a vendor target's dir names the vendored tree" {
    const files = [_]File{
        .{ .path = "live/BUILD.kdl", .contents = "terraform_module \"live\" {}\nterraform_modules_vendor \"get\" {\n    dir \"vendor/tf\"\n}\n" },
        .{ .path = "live/main.tf", .contents = "module \"vpc\" { source = \"git::https://example.com/vpc.git\" }\n" },
        .{ .path = "live/vendor/tf/modules.json", .contents = "{\"Modules\":[]}" },
        .{ .path = "live/vendor/tf/vpc/main.tf", .contents = "" },
        .{ .path = "live/terraform_modules/modules.json", .contents = "{\"Modules\":[]}" },
        .{ .path = "live/terraform_modules/other/main.tf", .contents = "" },
    };
    try expectSummary(&files, &.{
        "terraform_module live:live globs=*.tf,vendor/tf/** files=main.tf,vendor/tf/modules.json deps=",
        "terraform_module live/terraform_modules/other:other globs=*.tf files=main.tf deps=",
    });
    try expectTargets(&files, &.{
        "live:fmt-check terraform_fmt_check -> :live",
        "live:fmt terraform_fmt -> :live",
        "live:validate terraform_validate -> :live modules=vendor/tf",
        "live:plan terraform_plan -> :live",
        "live:apply terraform_apply -> :live",
        "live:destroy terraform_destroy -> :live",
        "live:get terraform_modules_vendor -> :live",
        "live/terraform_modules/other:fmt-check terraform_fmt_check -> :other",
        "live/terraform_modules/other:fmt terraform_fmt -> :other",
        "live/terraform_modules/other:validate terraform_validate -> :other",
        "live/terraform_modules/other:plan terraform_plan -> :other",
        "live/terraform_modules/other:apply terraform_apply -> :other",
        "live/terraform_modules/other:destroy terraform_destroy -> :other",
    });
}

test "a vendor dir outside the module, hidden, skipped by Sindri or with other characters fails" {
    for ([_][]const u8{ "../x", "", "a//b", "a/", "./x", ".vendor", "a/.b", "node_modules", "a/sindri-out", "a b", "it's", "a\\b" }) |dir| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try expectFailure(&.{
            .{ .path = "a/BUILD.kdl", .contents = try std.fmt.allocPrint(a, "terraform_modules_vendor \"v\" {{ dir \"{f}\" }}\n", .{std.zig.fmtString(dir)}) },
            .{ .path = "a/main.tf", .contents = "" },
        }, try std.fmt.allocPrint(a, "a/BUILD.kdl: terraform_modules_vendor dir \"{s}\" must be a relative path inside the module: letters, digits, '.', '_', '-' and '/', with no empty components, none starting with '.' and none named node_modules or sindri-out, which Sindri skips", .{dir}));
    }
}

test "a directory without Terraform files owns no vendored tree" {
    try expectSummary(&.{
        .{ .path = "BUILD.kdl", .contents = "genrule \"x\" {}\n" },
        .{ .path = "terraform_modules/vpc/main.tf", .contents = "" },
        .{ .path = "infra/BUILD.kdl", .contents = "terraform_modules_vendor \"v\" { dir \"live\" }\n" },
        .{ .path = "infra/live/main.tf", .contents = "" },
    }, &.{
        "terraform_module infra/live:live globs=*.tf files=main.tf deps=",
        "terraform_module terraform_modules/vpc:vpc globs=*.tf files=main.tf deps=",
    });
}

test "a vendored root whose providers come only from remote modules gets validate with modules, lock file or not" {
    try expectTargets(&.{
        .{ .path = "live/.terraform.lock.hcl", .contents = "" },
        .{ .path = "live/main.tf", .contents = "module \"vpc\" { source = \"example/vpc/aws\" }\n" },
        .{ .path = "live/terraform_modules/modules.json", .contents = "{\"Modules\":[]}" },
        .{ .path = "bare/main.tf", .contents = "module \"vpc\" { source = \"example/vpc/aws\" }\n" },
        .{ .path = "bare/terraform_modules/modules.json", .contents = "{\"Modules\":[]}" },
    }, &.{
        "bare:fmt-check terraform_fmt_check -> :bare",
        "bare:fmt terraform_fmt -> :bare",
        "bare:validate terraform_validate -> :bare modules=terraform_modules",
        "bare:plan terraform_plan -> :bare",
        "bare:apply terraform_apply -> :bare",
        "bare:destroy terraform_destroy -> :bare",
        "bare:modules-vendor terraform_modules_vendor -> :bare",
        "live:fmt-check terraform_fmt_check -> :live",
        "live:fmt terraform_fmt -> :live",
        "live:validate terraform_validate -> :live modules=terraform_modules",
        "live:plan terraform_plan -> :live",
        "live:apply terraform_apply -> :live",
        "live:destroy terraform_destroy -> :live",
        "live:modules-vendor terraform_modules_vendor -> :live",
    });
}

test "files in a vendored tree make no targets, locks or deps" {
    try expectTargets(&.{
        .{ .path = "main.tf", .contents = "module \"vpc\" { source = \"example/vpc/aws\" }\n" },
        .{ .path = "terraform_modules/modules.json", .contents = "{\"Modules\":[]}" },
        .{ .path = "terraform_modules/BUILD.kdl", .contents = "not valid KDL {" },
        .{ .path = "terraform_modules/vpc/BUILD.kdl", .contents = "terraform_modules_vendor \"v\" { dir \"../..\" }\n" },
        .{ .path = "terraform_modules/vpc/.terraform.lock.hcl", .contents = "" },
        .{ .path = "terraform_modules/vpc/main.tf", .contents = "module \"sub\" { source = \"./sub\" }\nresource \"aws_vpc\" \"v\" {}\n" },
        .{ .path = "terraform_modules/vpc/sub/main.tf", .contents = "" },
    }, &.{
        ":fmt-check terraform_fmt_check -> :root",
        ":fmt terraform_fmt -> :root",
        ":validate terraform_validate -> :root modules=terraform_modules",
        ":plan terraform_plan -> :root",
        ":apply terraform_apply -> :root",
        ":destroy terraform_destroy -> :root",
        ":modules-vendor terraform_modules_vendor -> :root",
    });
}

test "a vendored module needing providers gets validate with modules only when it has its own lock file" {
    try expectTargets(&.{
        .{ .path = "live/.terraform.lock.hcl", .contents = "" },
        .{ .path = "live/main.tf", .contents = "module \"vpc\" { source = \"example/vpc/aws\" }\nresource \"aws_s3_bucket\" \"b\" {}\n" },
        .{ .path = "live/terraform_modules/modules.json", .contents = "{\"Modules\":[]}" },
        .{ .path = "unpinned/main.tf", .contents = "module \"vpc\" { source = \"example/vpc/aws\" }\nresource \"aws_s3_bucket\" \"b\" {}\n" },
        .{ .path = "unpinned/terraform_modules/modules.json", .contents = "{\"Modules\":[]}" },
    }, &.{
        "live:fmt-check terraform_fmt_check -> :live",
        "live:fmt terraform_fmt -> :live",
        "live:validate terraform_validate -> :live modules=terraform_modules",
        "live:plan terraform_plan -> :live",
        "live:apply terraform_apply -> :live",
        "live:destroy terraform_destroy -> :live",
        "live:modules-vendor terraform_modules_vendor -> :live",
        "unpinned:fmt-check terraform_fmt_check -> :unpinned",
        "unpinned:fmt terraform_fmt -> :unpinned",
        "unpinned:plan terraform_plan -> :unpinned",
        "unpinned:apply terraform_apply -> :unpinned",
        "unpinned:destroy terraform_destroy -> :unpinned",
        "unpinned:modules-vendor terraform_modules_vendor -> :unpinned",
    });
}

test "a local module's remote call is vendored by its root" {
    try expectTargets(&.{
        .{ .path = "live/main.tf", .contents = "module \"net\" { source = \"../net\" }\n" },
        .{ .path = "live/terraform_modules/modules.json", .contents = "{\"Modules\":[]}" },
        .{ .path = "net/main.tf", .contents = "module \"vpc\" { source = \"example/vpc/aws\" }\n" },
    }, &.{
        "live:fmt-check terraform_fmt_check -> :live",
        "live:fmt terraform_fmt -> :live",
        "live:validate terraform_validate -> :live modules=terraform_modules",
        "live:plan terraform_plan -> :live",
        "live:apply terraform_apply -> :live",
        "live:destroy terraform_destroy -> :live",
        "live:modules-vendor terraform_modules_vendor -> :live",
        "net:fmt-check terraform_fmt_check -> :net",
        "net:fmt terraform_fmt -> :net",
    });
}

test "an unresolvable or computed source blocks validate and vendoring, vendored or not" {
    try expectTargets(&.{
        .{ .path = "missing/main.tf", .contents = "module \"vpc\" { source = \"example/vpc/aws\" }\nmodule \"x\" { source = \"../nothing\" }\n" },
        .{ .path = "missing/terraform_modules/modules.json", .contents = "{\"Modules\":[]}" },
        .{ .path = "computed/main.tf", .contents = "module \"vpc\" { source = \"example/vpc/aws\" }\nmodule \"x\" { source = var.s }\n" },
        .{ .path = "computed/terraform_modules/modules.json", .contents = "{\"Modules\":[]}" },
    }, &.{
        "computed:fmt-check terraform_fmt_check -> :computed",
        "computed:fmt terraform_fmt -> :computed",
        "computed:plan terraform_plan -> :computed",
        "computed:apply terraform_apply -> :computed",
        "computed:destroy terraform_destroy -> :computed",
        "missing:fmt-check terraform_fmt_check -> :missing",
        "missing:fmt terraform_fmt -> :missing",
        "missing:plan terraform_plan -> :missing",
        "missing:apply terraform_apply -> :missing",
        "missing:destroy terraform_destroy -> :missing",
    });
}

test "an existing vendor target keeps its name, and a taken name is not created" {
    try expectTargets(&.{
        .{ .path = "a/BUILD.kdl", .contents = "terraform_module \"a\" {}\nterraform_modules_vendor \"vendor\" {}\n" },
        .{ .path = "a/main.tf", .contents = "module \"vpc\" { source = \"example/vpc/aws\" }\n" },
        .{ .path = "b/BUILD.kdl", .contents = "terraform_module \"b\" {}\ngenrule \"modules-vendor\" {}\n" },
        .{ .path = "b/main.tf", .contents = "module \"vpc\" { source = \"example/vpc/aws\" }\n" },
    }, &.{
        "a:fmt-check terraform_fmt_check -> :a",
        "a:fmt terraform_fmt -> :a",
        "a:plan terraform_plan -> :a",
        "a:apply terraform_apply -> :a",
        "a:destroy terraform_destroy -> :a",
        "a:vendor terraform_modules_vendor -> :a",
        "b:fmt-check terraform_fmt_check -> :b",
        "b:fmt terraform_fmt -> :b",
        "b:plan terraform_plan -> :b",
        "b:apply terraform_apply -> :b",
        "b:destroy terraform_destroy -> :b",
    });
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

test "a rule skipped in the whole scope is not created anywhere" {
    try expectSkipping(&.{
        .{ .path = "infra/live/main.tf", .contents = "module \"net\" {\n  source = \"../modules/network\"\n}\n" },
        .{ .path = "infra/modules/network/main.tf", .contents = "" },
        .{ .path = "infra/tools/main.tf", .contents = "" },
    }, .{ .list = &.{.{ .rule = "terraform_apply", .in = &.{"**"} }} }, &.{
        "infra/live:fmt-check terraform_fmt_check -> :live",
        "infra/live:fmt terraform_fmt -> :live",
        "infra/live:validate terraform_validate -> :live",
        "infra/live:plan terraform_plan -> :live",
        "infra/live:destroy terraform_destroy -> :live",
        "infra/modules/network:fmt-check terraform_fmt_check -> :network",
        "infra/modules/network:fmt terraform_fmt -> :network",
        "infra/modules/network:validate terraform_validate -> :network",
        "infra/tools:fmt-check terraform_fmt_check -> :tools",
        "infra/tools:fmt terraform_fmt -> :tools",
        "infra/tools:validate terraform_validate -> :tools",
        "infra/tools:plan terraform_plan -> :tools",
        "infra/tools:destroy terraform_destroy -> :tools",
    });
}

test "a rule skipped in a directory glob is not created in the directories it matches" {
    try expectSkipping(&.{
        .{ .path = "infra/live/main.tf", .contents = "" },
        .{ .path = "infra/modules/main.tf", .contents = "" },
        .{ .path = "infra/modules/dns/main.tf", .contents = "" },
    }, .{ .list = &.{
        .{ .rule = "terraform_plan", .in = &.{"infra/modules/**"} },
        .{ .rule = "terraform_apply", .in = &.{"infra/modules/**"} },
        .{ .rule = "terraform_destroy", .in = &.{"infra/modules/**"} },
        .{ .rule = "terraform_fmt", .in = &.{"infra/live"} },
    } }, &.{
        "infra/live:fmt-check terraform_fmt_check -> :live",
        "infra/live:validate terraform_validate -> :live",
        "infra/live:plan terraform_plan -> :live",
        "infra/live:apply terraform_apply -> :live",
        "infra/live:destroy terraform_destroy -> :live",
        "infra/modules:fmt-check terraform_fmt_check -> :modules",
        "infra/modules:fmt terraform_fmt -> :modules",
        "infra/modules:validate terraform_validate -> :modules",
        "infra/modules/dns:fmt-check terraform_fmt_check -> :dns",
        "infra/modules/dns:fmt terraform_fmt -> :dns",
        "infra/modules/dns:validate terraform_validate -> :dns",
    });
}

test "an existing target of a skipped rule is not returned" {
    try expectSkipping(&.{
        .{ .path = "a/BUILD.kdl", .contents = "terraform_module \"a\" {}\nterraform_plan \"preview\" { deps \":a\" }\n" },
        .{ .path = "a/main.tf", .contents = "" },
    }, .{ .list = &.{.{ .rule = "terraform_plan", .in = &.{"**"} }} }, &.{
        "a:fmt-check terraform_fmt_check -> :a",
        "a:fmt terraform_fmt -> :a",
        "a:validate terraform_validate -> :a",
        "a:apply terraform_apply -> :a",
        "a:destroy terraform_destroy -> :a",
    });
}

test "skipping terraform_destroy keeps plan and apply, in the whole scope or in the directories a glob matches" {
    const files = [_]File{
        .{ .path = "infra/live/main.tf", .contents = "" },
        .{ .path = "infra/examples/basic/main.tf", .contents = "" },
    };
    try expectSkipping(&files, .{ .list = &.{.{ .rule = "terraform_destroy", .in = &.{"**"} }} }, &.{
        "infra/examples/basic:fmt-check terraform_fmt_check -> :basic",
        "infra/examples/basic:fmt terraform_fmt -> :basic",
        "infra/examples/basic:validate terraform_validate -> :basic",
        "infra/examples/basic:plan terraform_plan -> :basic",
        "infra/examples/basic:apply terraform_apply -> :basic",
        "infra/live:fmt-check terraform_fmt_check -> :live",
        "infra/live:fmt terraform_fmt -> :live",
        "infra/live:validate terraform_validate -> :live",
        "infra/live:plan terraform_plan -> :live",
        "infra/live:apply terraform_apply -> :live",
    });
    try expectSkipping(&files, .{ .list = &.{.{ .rule = "terraform_destroy", .in = &.{"infra/examples/**"} }} }, &.{
        "infra/examples/basic:fmt-check terraform_fmt_check -> :basic",
        "infra/examples/basic:fmt terraform_fmt -> :basic",
        "infra/examples/basic:validate terraform_validate -> :basic",
        "infra/examples/basic:plan terraform_plan -> :basic",
        "infra/examples/basic:apply terraform_apply -> :basic",
        "infra/live:fmt-check terraform_fmt_check -> :live",
        "infra/live:fmt terraform_fmt -> :live",
        "infra/live:validate terraform_validate -> :live",
        "infra/live:plan terraform_plan -> :live",
        "infra/live:apply terraform_apply -> :live",
        "infra/live:destroy terraform_destroy -> :live",
    });
}

test "declare lists terraform_module as required and every companion as a default with its target name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Declared = struct {
        protocol: i64,
        files: []const []const u8,
        rules: []const struct { rule: []const u8, kind: []const u8, name: ?[]const u8 = null, when: []const u8 },
        options: []const std.json.Value,
    };
    const got = try std.json.parseFromSliceLeaky(Declared, a, try root.respond(a,
        \\{"protocol":3,"request":"declare"}
    ), .{});
    try testing.expectEqual(3, got.protocol);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "**/BUILD.kdl", "**/.terraform.lock.hcl", "**/modules.json", "**/*.tf", "**/*.tofu", "**/*.tf.json", "**/*.tofu.json", "**/*.tftest.hcl", "**/*.tftest.json" }), got.files);
    try testing.expectEqual(0, got.options.len);
    var lines: std.ArrayList([]const u8) = .empty;
    for (got.rules) |r| {
        try testing.expect(r.when.len > 0);
        try lines.append(a, try std.fmt.allocPrint(a, "{s} {s} {s}", .{ r.rule, r.kind, r.name orelse "-" }));
    }
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        "terraform_module required -",
        "terraform_fmt_check default fmt-check",
        "terraform_fmt default fmt",
        "terraform_validate default validate",
        "terraform_test default test",
        "terraform_plan default plan",
        "terraform_apply default apply",
        "terraform_destroy default destroy",
        "terraform_modules_vendor default modules-vendor",
    }), lines.items);
}

test "respond: the resolve request, with skips" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        \\{"protocol":3,"packages":[{"dir":"a","targets":[{"rule":"terraform_module","name":"a","srcs":[],"globs":["*.tf"],"files":["main.tf"],"provides":[],"deps":[{"dir":"b","name":"b"}]},{"rule":"terraform_fmt_check","name":"fmt-check","srcs":[],"globs":[],"provides":[],"deps":[{"dir":"a","name":"a"}]},{"rule":"terraform_fmt","name":"fmt","srcs":[],"globs":[],"provides":[],"deps":[{"dir":"a","name":"a"}]},{"rule":"terraform_validate","name":"validate","srcs":[],"globs":[],"provides":[],"deps":[{"dir":"a","name":"a"}]},{"rule":"terraform_plan","name":"plan","srcs":[],"globs":[],"provides":[],"deps":[{"dir":"a","name":"a"}]},{"rule":"terraform_apply","name":"apply","srcs":[],"globs":[],"provides":[],"deps":[{"dir":"a","name":"a"}]},{"rule":"terraform_destroy","name":"destroy","srcs":[],"globs":[],"provides":[],"deps":[{"dir":"a","name":"a"}]}]},{"dir":"b","targets":[{"rule":"terraform_module","name":"b","srcs":[],"globs":["*.tf"],"files":["main.tf"],"provides":[],"deps":[]},{"rule":"terraform_fmt_check","name":"fmt-check","srcs":[],"globs":[],"provides":[],"deps":[{"dir":"b","name":"b"}]},{"rule":"terraform_fmt","name":"fmt","srcs":[],"globs":[],"provides":[],"deps":[{"dir":"b","name":"b"}]},{"rule":"terraform_validate","name":"validate","srcs":[],"globs":[],"provides":[],"deps":[{"dir":"b","name":"b"}]}]}]}
    , try root.respond(a,
        \\{"protocol":3,"request":"resolve","files":[{"path":"a/main.tf","contents":"module \"b\" {\n source = \"../b\"\n}\n"},{"path":"b/main.tf","contents":""}],"skip":[],"options":{}}
    ));
    try testing.expectEqualStrings(
        \\{"protocol":3,"packages":[{"dir":"a","targets":[{"rule":"terraform_module","name":"a","srcs":[".terraform.lock.hcl"],"globs":["*.tf"],"files":[".terraform.lock.hcl","main.tf"],"provides":[],"deps":[]},{"rule":"terraform_fmt","name":"fmt","srcs":[],"globs":[],"provides":[],"deps":[{"dir":"a","name":"a"}]},{"rule":"terraform_validate","name":"validate","srcs":[],"globs":[],"provides":[],"deps":[{"dir":"a","name":"a"}]},{"rule":"terraform_plan","name":"plan","srcs":[],"globs":[],"provides":[],"deps":[{"dir":"a","name":"a"}]},{"rule":"terraform_destroy","name":"destroy","srcs":[],"globs":[],"provides":[],"deps":[{"dir":"a","name":"a"}]}]}]}
    , try root.respond(a,
        \\{"protocol":3,"request":"resolve","files":[{"path":"a/.terraform.lock.hcl","contents":""},{"path":"a/main.tf","contents":"resource \"aws_vpc\" \"v\" {}\n"}],"skip":[{"rule":"terraform_apply","in":["**"]},{"rule":"terraform_fmt_check","in":["a"]}],"options":{}}
    ));
}

test "respond refuses another sync protocol, the protocol 1 files request and an unknown request" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        \\{"protocol":3,"error":"unsupported sync protocol 1"}
    , try root.respond(a, "{\"protocol\":1,\"request\":\"files\"}"));
    try testing.expectEqualStrings(
        \\{"protocol":3,"error":"unknown request"}
    , try root.respond(a, "{\"protocol\":3,\"request\":\"files\"}"));
    try testing.expectEqualStrings(
        \\{"protocol":3,"error":"malformed sync request"}
    , try root.respond(a, "{\"request\":\"declare\"}"));
}

test "a module with a test file in tests/ gets test, and its fmt-check takes the formatted files under tests/" {
    try expectTargets(&.{
        .{ .path = "kms/.terraform.lock.hcl", .contents = "" },
        .{ .path = "kms/main.tf", .contents = "resource \"aws_kms_key\" \"this\" {}\n" },
        .{ .path = "kms/tests/key.tftest.hcl", .contents = "mock_provider \"aws\" {}\n" },
        .{ .path = "kms/tests/policy.tftest.json", .contents = "{}" },
        .{ .path = "kms/tests/evaluator/BUILD.kdl", .contents = "terraform_module \"evaluator\" {}\n" },
        .{ .path = "kms/tests/evaluator/main.tf", .contents = "module \"kms\" {\n  source = \"../..\"\n}\n" },
        .{ .path = "kms/tests/fixtures/data.tf.json", .contents = "{}" },
        .{ .path = "kms/tests/fixtures/extra.tofu", .contents = "" },
    }, &.{
        "kms:fmt-check terraform_fmt_check -> :kms globs=tests/**/*.tf,tests/**/*.tftest.hcl,tests/**/*.tofu files=tests/evaluator/main.tf,tests/fixtures/extra.tofu,tests/key.tftest.hcl",
        "kms:fmt terraform_fmt -> :kms",
        "kms:validate terraform_validate -> :kms",
        "kms:test terraform_test -> :kms globs=tests/**",
        "kms:plan terraform_plan -> :kms",
        "kms:apply terraform_apply -> :kms",
        "kms:destroy terraform_destroy -> :kms",
    });
}

test "a test file at the workspace root's tests/ belongs to the root module" {
    try expectTargets(&.{
        .{ .path = "main.tf", .contents = "resource \"terraform_data\" \"x\" {}\n" },
        .{ .path = "tests/main.tftest.hcl", .contents = "" },
    }, &.{
        ":fmt-check terraform_fmt_check -> :root globs=tests/**/*.tftest.hcl files=tests/main.tftest.hcl",
        ":fmt terraform_fmt -> :root",
        ":validate terraform_validate -> :root",
        ":test terraform_test -> :root globs=tests/**",
        ":plan terraform_plan -> :root",
        ":apply terraform_apply -> :root",
        ":destroy terraform_destroy -> :root",
    });
}

test "directories under a module's tests/ are not modules: their calls make no dep and no caller" {
    try expectSummary(&.{
        .{ .path = "kms/main.tf", .contents = "" },
        .{ .path = "kms/tests/evaluator/main.tf", .contents = "module \"kms\" {\n  source = \"../..\"\n}\n" },
        .{ .path = "kms/tests/.terraform.lock.hcl", .contents = "" },
        .{ .path = "infra/tests/main.tf", .contents = "" },
    }, &.{
        "terraform_module infra/tests:tests globs=*.tf files=main.tf deps=",
        "terraform_module kms:kms globs=*.tf files=main.tf deps=",
    });
}

test "no test without a test file directly in tests/, nor without validate, nor under a taken name" {
    try expectTargets(&.{
        .{ .path = "fixtures-only/main.tf", .contents = "" },
        .{ .path = "fixtures-only/tests/fixtures/main.tf", .contents = "" },
        .{ .path = "fixtures-only/tests/nested/deep.tftest.hcl", .contents = "" },
        .{ .path = "beside/main.tf", .contents = "" },
        .{ .path = "beside/main.tftest.hcl", .contents = "" },
        .{ .path = "unlocked/main.tf", .contents = "resource \"aws_vpc\" \"v\" {}\n" },
        .{ .path = "unlocked/tests/a.tftest.hcl", .contents = "" },
        .{ .path = "taken/BUILD.kdl", .contents = "terraform_module \"taken\" {}\nrun_test \"test\" {}\n" },
        .{ .path = "taken/main.tf", .contents = "" },
        .{ .path = "taken/tests/a.tftest.hcl", .contents = "" },
        .{ .path = "kept/BUILD.kdl", .contents = "terraform_module \"kept\" {}\nterraform_test \"unit\" {}\n" },
        .{ .path = "kept/main.tf", .contents = "resource \"aws_vpc\" \"v\" {}\n" },
    }, &.{
        "beside:fmt-check terraform_fmt_check -> :beside",
        "beside:fmt terraform_fmt -> :beside",
        "beside:validate terraform_validate -> :beside",
        "beside:plan terraform_plan -> :beside",
        "beside:apply terraform_apply -> :beside",
        "beside:destroy terraform_destroy -> :beside",
        "fixtures-only:fmt-check terraform_fmt_check -> :fixtures-only globs=tests/**/*.tf,tests/**/*.tftest.hcl files=tests/fixtures/main.tf,tests/nested/deep.tftest.hcl",
        "fixtures-only:fmt terraform_fmt -> :fixtures-only",
        "fixtures-only:validate terraform_validate -> :fixtures-only",
        "fixtures-only:plan terraform_plan -> :fixtures-only",
        "fixtures-only:apply terraform_apply -> :fixtures-only",
        "fixtures-only:destroy terraform_destroy -> :fixtures-only",
        "kept:fmt-check terraform_fmt_check -> :kept",
        "kept:fmt terraform_fmt -> :kept",
        "kept:unit terraform_test -> :kept globs=tests/**",
        "kept:plan terraform_plan -> :kept",
        "kept:apply terraform_apply -> :kept",
        "kept:destroy terraform_destroy -> :kept",
        "taken:fmt-check terraform_fmt_check -> :taken globs=tests/**/*.tftest.hcl files=tests/a.tftest.hcl",
        "taken:fmt terraform_fmt -> :taken",
        "taken:validate terraform_validate -> :taken",
        "taken:plan terraform_plan -> :taken",
        "taken:apply terraform_apply -> :taken",
        "taken:destroy terraform_destroy -> :taken",
        "unlocked:fmt-check terraform_fmt_check -> :unlocked globs=tests/**/*.tftest.hcl files=tests/a.tftest.hcl",
        "unlocked:fmt terraform_fmt -> :unlocked",
        "unlocked:plan terraform_plan -> :unlocked",
        "unlocked:apply terraform_apply -> :unlocked",
        "unlocked:destroy terraform_destroy -> :unlocked",
    });
}

test "a vendored module's test takes modules, as its validate does, and skipping terraform_test removes it" {
    const files = [_]File{
        .{ .path = "live/main.tf", .contents = "module \"label\" {\n  source = \"cloudposse/label/null\"\n}\n" },
        .{ .path = "live/terraform_modules/modules.json", .contents = "{}" },
        .{ .path = "live/tests/a.tftest.hcl", .contents = "" },
    };
    try expectTargets(&files, &.{
        "live:fmt-check terraform_fmt_check -> :live globs=tests/**/*.tftest.hcl files=tests/a.tftest.hcl",
        "live:fmt terraform_fmt -> :live",
        "live:validate terraform_validate -> :live modules=terraform_modules",
        "live:test terraform_test -> :live modules=terraform_modules globs=tests/**",
        "live:plan terraform_plan -> :live",
        "live:apply terraform_apply -> :live",
        "live:destroy terraform_destroy -> :live",
        "live:modules-vendor terraform_modules_vendor -> :live",
    });
    try expectSkipping(&files, .{ .list = &.{.{ .rule = "terraform_test", .in = &.{"**"} }} }, &.{
        "live:fmt-check terraform_fmt_check -> :live globs=tests/**/*.tftest.hcl files=tests/a.tftest.hcl",
        "live:fmt terraform_fmt -> :live",
        "live:validate terraform_validate -> :live modules=terraform_modules",
        "live:plan terraform_plan -> :live",
        "live:apply terraform_apply -> :live",
        "live:destroy terraform_destroy -> :live",
        "live:modules-vendor terraform_modules_vendor -> :live",
    });
}
