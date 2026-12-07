const std = @import("std");
const testing = std.testing;
const hcl = @import("hcl.zig");

fn render(a: std.mem.Allocator, modules: []const hcl.Module) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (modules) |m| try out.append(a, try std.fmt.allocPrint(a, "{s}={s}", .{ m.name, m.source orelse "<none>" }));
    return out.items;
}

fn expectModules(src: []const u8, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    testing.expectEqualDeep(expected, try render(a, try hcl.modules(a, src))) catch |err| {
        std.debug.print("source:\n{s}\n", .{src});
        return err;
    };
}

const Case = struct { name: []const u8, src: []const u8, expected: []const []const u8 };

const cases = [_]Case{
    .{ .name = "plain", .src =
    \\module "network" {
    \\  source = "./modules/network"
    \\  cidr   = "10.0.0.0/16"
    \\}
    , .expected = &.{"network=./modules/network"} },
    .{ .name = "one line", .src = "module \"a\" { source = \"../a\" }\nmodule \"b\" {source=\"../b\"}", .expected = &.{ "a=../a", "b=../b" } },
    .{ .name = "identifier label", .src = "module a {\n  source = \"./a\"\n}\n", .expected = &.{"a=./a"} },
    .{ .name = "registry and git sources", .src =
    \\module "vpc" {
    \\  source  = "terraform-aws-modules/vpc/aws"
    \\  version = "~> 5.0"
    \\}
    \\module "git" {
    \\  source = "git::https://example.com/m.git//sub?ref=v1"
    \\}
    , .expected = &.{ "vpc=terraform-aws-modules/vpc/aws", "git=git::https://example.com/m.git//sub?ref=v1" } },
    .{ .name = "comments", .src =
    \\# module "hash" { source = "./hash" }
    \\// module "slashes" { source = "./slashes" }
    \\/* module "block" {
    \\  source = "./block"
    \\} */
    \\module "real" { # source = "./wrong"
    \\  // source = "./wrong"
    \\  /* source = "./wrong" */ source = "./right" # trailing
    \\}
    , .expected = &.{"real=./right"} },
    .{ .name = "strings with braces and the word module", .src =
    \\locals {
    \\  a = "module \"x\" { source = \"./x\" }"
    \\  b = "}}}"
    \\  c = "{{{"
    \\}
    \\module "after" {
    \\  description = "} module \"y\" {"
    \\  source = "./after"
    \\}
    , .expected = &.{"after=./after"} },
    .{ .name = "heredocs", .src =
    \\locals {
    \\  doc = <<EOT
    \\}
    \\module "fake" {
    \\  source = "./fake"
    \\EOT
    \\  indented = <<-EOT
    \\    }}} module "fake2" {
    \\    EOT
    \\}
    \\module "real" {
    \\  source = "./real"
    \\}
    , .expected = &.{"real=./real"} },
    .{ .name = "nested blocks and other block types", .src =
    \\resource "terraform_data" "x" {
    \\  source = "./not-a-module"
    \\  module "inner" {
    \\    source = "./inner"
    \\  }
    \\}
    \\module "outer" {
    \\  providers = {
    \\    null = null.alt
    \\  }
    \\  lifecycle {
    \\    source = "./nested"
    \\  }
    \\  dynamic "x" {
    \\    for_each = { a = { source = "./map" } }
    \\    content {}
    \\  }
    \\  source = "./outer"
    \\}
    , .expected = &.{"outer=./outer"} },
    .{ .name = "nested source before the real one", .src =
    \\module "m" {
    \\  settings { source = "./nested" }
    \\  source = "./m"
    \\}
    , .expected = &.{"m=./m"} },
    .{ .name = "non-literal sources", .src =
    \\module "var" {
    \\  source = var.path
    \\}
    \\module "template" {
    \\  source = "./${var.dir}"
    \\}
    \\module "concat" {
    \\  source = "./a" + "/b"
    \\}
    \\module "call" {
    \\  source = format("./%s", "x")
    \\}
    \\module "heredoc" {
    \\  source = <<EOT
    \\./h
    \\EOT
    \\}
    , .expected = &.{ "var=<none>", "template=<none>", "concat=<none>", "call=<none>", "heredoc=<none>" } },
    .{ .name = "escapes", .src =
    \\module "esc" {
    \\  source = "./a\\b"
    \\}
    \\module "dollar" {
    \\  source = "./$${x}"
    \\}
    \\module "unicode" {
    \\  source = "./\u0061"
    \\}
    \\module "bad" {
    \\  source = "./\uZZ"
    \\}
    , .expected = &.{ "esc=./a\\b", "dollar=./${x}", "unicode=./a", "bad=<none>" } },
    .{ .name = "unicode heredoc marker", .src = "locals {\n  h = <<終\nmodule \"fake\" {\n  source = \"./fake\"\n}\n終\n}\nmodule \"m\" { source = \"./m\" }\n", .expected = &.{"m=./m"} },
    .{ .name = "templates with nested strings and braces", .src =
    \\locals {
    \\  t = "${jsonencode({ a = "}" })} %{ if true }{%{ endif }"
    \\  module = "x"
    \\}
    \\module "after" {
    \\  source = "./after"
    \\}
    , .expected = &.{"after=./after"} },
    .{ .name = "multi-line expressions", .src =
    \\locals {
    \\  list = [
    \\    "}",
    \\    {
    \\      source = "./x"
    \\    },
    \\  ]
    \\}
    \\module "m" {
    \\  count = (
    \\    1
    \\  )
    \\  source = "./m"
    \\}
    , .expected = &.{"m=./m"} },
    .{ .name = "first source wins", .src = "module \"m\" {\n  source = \"./one\"\n  source = \"./two\"\n}\n", .expected = &.{"m=./one"} },
    .{ .name = "module without source", .src = "module \"m\" {\n  version = \"1\"\n}\n", .expected = &.{"m=<none>"} },
    .{ .name = "module with two labels", .src = "module \"a\" \"b\" {\n  source = \"./a\"\n}\n", .expected = &.{} },
    .{ .name = "module as an attribute", .src = "module = { source = \"./x\" }\nmodule \"m\" {\n  source = \"./m\"\n}\n", .expected = &.{"m=./m"} },
    .{ .name = "crlf", .src = "module \"m\" {\r\n  source = \"./m\"\r\n}\r\n", .expected = &.{"m=./m"} },
    .{ .name = "unterminated string", .src = "locals {\n  a = \"oops\n}\nmodule \"m\" {\n  source = \"./m\"\n}\n", .expected = &.{"m=./m"} },
    .{ .name = "stray closing brace", .src = "}\nmodule \"m\" {\n  source = \"./m\"\n}\n", .expected = &.{"m=./m"} },
    .{ .name = "unterminated block", .src = "module \"m\" {\n  source = \"./m\"\n", .expected = &.{"m=./m"} },
    .{ .name = "empty", .src = "", .expected = &.{} },
};

test "modules: table" {
    for (cases) |c| {
        expectModules(c.src, c.expected) catch |err| {
            std.debug.print("case: {s}\n", .{c.name});
            return err;
        };
    }
}

const noise = [_][]const u8{
    "# module \"n\" { source = \"./noise\" }\n",
    "// module \"n\" { source = \"./noise\" }\n",
    "/* module \"n\" {\n source = \"./noise\"\n} */\n",
    "locals {\n  s = \"module \\\"n\\\" { source = \\\"./noise\\\" } }}\"\n}\n",
    "locals {\n  h = <<EOT\nmodule \"n\" {\n  source = \"./noise\"\n}\n}\nEOT\n}\n",
    "resource \"terraform_data\" \"n\" {\n  source = \"./noise\"\n  module \"n\" { source = \"./noise\" }\n}\n",
    "variable \"v\" {\n  default = { source = \"./noise\", list = [\"{\", \"}\"] }\n}\n",
    "locals { t = \"${ { a = \"}\" } } %{ for x in [] }}%{ endfor }\" }\n",
};

const items = [_]struct { src: []const u8, expected: []const u8 }{
    .{ .src = "module \"a\" {\n  source = \"./a\"\n}\n", .expected = "a=./a" },
    .{ .src = "module \"b\" { source = \"../b\" }\n", .expected = "b=../b" },
    .{ .src = "module \"c\" {\n  inner {\n    source = \"./wrong\"\n  }\n  source = \"registry/c/x\"\n}\n", .expected = "c=registry/c/x" },
};

test "modules: noise between items does not change the result" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var round: usize = 0;
    while (round < 500) : (round += 1) {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var src: std.ArrayList(u8) = .empty;
        var expected: std.ArrayList([]const u8) = .empty;
        const count = random.uintLessThan(usize, 6);
        for (0..count) |_| {
            for (0..random.uintLessThan(usize, 3)) |_| try src.appendSlice(a, noise[random.uintLessThan(usize, noise.len)]);
            const item = items[random.uintLessThan(usize, items.len)];
            try src.appendSlice(a, item.src);
            try expected.append(a, item.expected);
        }
        try expectModules(src.items, expected.items);
    }
}

test "modules: arbitrary bytes and truncations never fail" {
    var prng = std.Random.DefaultPrng.init(0xbadc0de);
    const random = prng.random();
    const alphabet = "module source = \"{}[]()#/*\\$%<<-EOT\n\r\t ";
    var round: usize = 0;
    while (round < 2000) : (round += 1) {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const len = random.uintLessThan(usize, 200);
        const buf = try a.alloc(u8, len);
        for (buf) |*b| b.* = if (random.boolean()) alphabet[random.uintLessThan(usize, alphabet.len)] else random.int(u8);
        _ = try hcl.modules(a, buf);
        for (noise) |n| _ = try hcl.modules(a, n[0..random.uintLessThan(usize, n.len + 1)]);
    }
}

test "jsonModules" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\{
        \\  "module": {
        \\    "a": { "source": "./a" },
        \\    "b": [{ "source": "../b", "version": "1" }],
        \\    "t": { "source": "./${var.x}" },
        \\    "e": { "source": "./$${x}/%%{y}" },
        \\    "n": { "count": 1 }
        \\  },
        \\  "resource": { "terraform_data": { "x": { "source": "./not" } } }
        \\}
    ;
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "a=./a", "b=../b", "t=<none>", "e=./${x}/%{y}", "n=<none>" }), try render(a, try hcl.jsonModules(a, src)));
    try testing.expectEqualDeep(@as([]const []const u8, &.{"m=./m"}), try render(a, try hcl.jsonModules(a, "{\"module\": [{\"m\": {\"source\": \"./m\"}}]}")));
    try testing.expectEqual(@as(usize, 0), (try hcl.jsonModules(a, "{}")).len);
    try testing.expectError(error.InvalidJson, hcl.jsonModules(a, "{"));
    try testing.expectError(error.InvalidJson, hcl.jsonModules(a, "[]"));
}

fn expectProviders(src: []const u8, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    testing.expectEqualDeep(expected, (try hcl.scan(a, src)).providers) catch |err| {
        std.debug.print("source:\n{s}\n", .{src});
        return err;
    };
}

test "scan: the providers a module needs, besides the built-in one" {
    try expectProviders(
        \\terraform {
        \\  backend "s3" {}
        \\  required_providers {
        \\    terraform = { source = "terraform.io/builtin/terraform" }
        \\    aws = {
        \\      source  = "hashicorp/aws"
        \\      version = "~> 5.0"
        \\    }
        \\    legacy = "~> 1.0"
        \\  }
        \\}
        \\provider "google" {
        \\  region = "x"
        \\}
        \\resource "terraform_data" "d" {}
        \\resource "random_id" "r" {}
        \\data "http" "h" {}
        \\ephemeral "vault_token" "t" {}
        \\check "health" {
        \\  data "dns_a_record_set" "a" {}
        \\  assert { condition = true }
        \\}
        \\locals {
        \\  required_providers = { not = "a provider" }
        \\  x = "resource \"nope_thing\" \"x\" {}"
        \\}
        \\# provider "commented" {}
        \\module "m" {
        \\  source = "./m"
        \\  providers = { aws = aws.west }
        \\}
        \\resource null_resource bare {}
    , &.{ "aws", "legacy", "google", "random", "http", "vault", "dns", "null" });
    try expectProviders("resource \"terraform_data\" \"x\" {}\ndata \"terraform_remote_state\" \"s\" {}\n", &.{});
    try expectProviders(
        \\terraform {
        \\  required_providers {
        \\    terraform = { source = "hashicorp/random" }
        \\  }
        \\}
        \\terraform {
        \\  required_providers {
        \\    terraform = { version = ">= 1" }
        \\  }
        \\}
        \\terraform {
        \\  required_providers {
        \\    terraform = "~> 1.0"
        \\    terraform = {
        \\      source = "terraform.io/builtin/terraform"
        \\    }
        \\  }
        \\}
    , &.{ "terraform", "terraform" });
    try expectProviders("variable \"v\" {}\noutput \"o\" { value = 1 }\nlocals { a = 1 }\n", &.{});
}

test "jsonScan: providers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\{
        \\  "terraform": [{ "required_providers": { "aws": { "source": "hashicorp/aws" }, "terraform": { "source": "terraform.io/builtin/terraform" } } }],
        \\  "provider": { "google": {} },
        \\  "resource": { "terraform_data": { "x": {} }, "random_id": { "r": {} } },
        \\  "data": [{ "http": { "h": {} } }],
        \\  "ephemeral": { "vault_token": { "t": {} } },
        \\  "check": { "c": { "data": { "dns_a_record_set": { "a": {} } } } },
        \\  "locals": { "provider": "no" }
        \\}
    ;
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "random", "http", "vault", "google", "aws", "dns" }), (try hcl.jsonScan(a, src)).providers);
    try testing.expectEqual(@as(usize, 0), (try hcl.jsonScan(a, "{\"resource\": {\"terraform_data\": {}}}")).providers.len);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"terraform"}), (try hcl.jsonScan(a, "{\"terraform\": {\"required_providers\": {\"terraform\": {\"source\": \"hashicorp/random\"}}}}")).providers);
}
