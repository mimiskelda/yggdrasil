const std = @import("std");
const testing = std.testing;
const root = @import("root.zig");
const store = @import("store.zig");

const Response = store.Response;
const Entry = store.Entry;

const null_sha = "1111111111111111111111111111111111111111111111111111111111111111";
const thing_sha = "2222222222222222222222222222222222222222222222222222222222222222";
const other_sha = "3333333333333333333333333333333333333333333333333333333333333333";
const null_h1 = "h1:QndFF1wgpGrSCSgXh/utIOAUZhth3+XHBUCWzqX+H0c=";

const lock_path = "infra/live/.terraform.lock.hcl";
const lock_file =
    \\# This file is maintained automatically by "tofu init".
    \\provider "registry.opentofu.org/hashicorp/null" {
    \\  version     = "3.2.3"
    \\  constraints = "~> 3.2"
    \\  hashes = [
++ "\n    \"" ++ null_h1 ++ "\",\n    \"zh:" ++ null_sha ++ "\",\n    \"zh:" ++ other_sha ++ "\",\n" ++
    \\  ]
    \\}
    \\
    \\provider "example.com/acme/thing" {
    \\  version = "1.0.0"
    \\  hashes = [
++ "\n    \"h1:thing=\",\n    \"zh:" ++ thing_sha ++ "\",\n" ++
    \\  ]
    \\}
    \\
;

const Lockfile = struct { path: []const u8, contents: []const u8 };

const Call = struct {
    protocol: i64 = 3,
    request: []const u8 = "store",
    lock: []const u8 = lock_file,
    lockfiles: ?[]const Lockfile = null,
    os: []const u8 = "linux",
    arch: []const u8 = "x86_64",
    round: i64 = 0,
    responses: []const Response = &.{},
    listing: []const Entry = &.{},
};

fn send(a: std.mem.Allocator, c: Call) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    try jws.write(.{
        .protocol = c.protocol,
        .request = c.request,
        .store = "terraform-providers",
        .lockfiles = c.lockfiles orelse &[_]Lockfile{.{ .path = lock_path, .contents = c.lock }},
        .platform = .{ .os = c.os, .arch = c.arch },
        .round = c.round,
        .responses = c.responses,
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

const discovery = [_]Response{
    .{ .url = "https://registry.opentofu.org/.well-known/terraform.json", .status = 200, .body = "{\"modules.v1\":\"/v1/modules/\",\"providers.v1\":\"/v1/providers/\"}" },
    .{ .url = "https://example.com/.well-known/terraform.json", .status = 200, .body = "{\"providers.v1\":\"https://providers.example.net/tf/v1/\"}" },
};

const null_endpoint = "https://registry.opentofu.org/v1/providers/hashicorp/null/3.2.3/download/linux/amd64";
const thing_endpoint = "https://providers.example.net/tf/v1/acme/thing/1.0.0/download/linux/amd64";

const downloads = [_]Response{
    .{ .url = null_endpoint, .status = 200, .body = "{\"protocols\":[\"5.0\"],\"os\":\"linux\",\"arch\":\"amd64\",\"filename\":\"terraform-provider-null_3.2.3_linux_amd64.zip\",\"download_url\":\"https://github.com/opentofu/terraform-provider-null/releases/download/v3.2.3/terraform-provider-null_3.2.3_linux_amd64.zip\",\"shasum\":\"" ++ null_sha ++ "\"}" },
    .{ .url = thing_endpoint, .status = 200, .body = "{\"os\":\"linux\",\"arch\":\"amd64\",\"filename\":\"thing.zip\",\"download_url\":\"../../files/thing_linux_amd64.zip\",\"shasum\":\"" ++ thing_sha ++ "\"}" },
};

test "round 0 fetches service discovery once per host" {
    try expectReply(.{}, "{\"protocol\":3,\"fetch\":[\"https://registry.opentofu.org/.well-known/terraform.json\",\"https://example.com/.well-known/terraform.json\"]}");
}

test "round 1 resolves relative and absolute providers.v1 into download endpoints" {
    try expectReply(.{ .round = 1, .responses = &discovery }, "{\"protocol\":3,\"fetch\":[\"" ++ null_endpoint ++ "\",\"" ++ thing_endpoint ++ "\"]}");
}

test "round 1 maps the platform to Terraform's names" {
    var responses = discovery;
    responses[1].body = "{\"providers.v1\":\"/v1/providers/\"}";
    try expectReply(.{ .os = "macos", .arch = "aarch64", .round = 1, .responses = &responses }, "{\"protocol\":3,\"fetch\":[\"https://registry.opentofu.org/v1/providers/hashicorp/null/3.2.3/download/darwin/arm64\",\"https://example.com/v1/providers/acme/thing/1.0.0/download/darwin/arm64\"]}");
}

test "round 2 emits one verified archive per provider in the filesystem-mirror layout" {
    try expectReply(.{ .round = 2, .responses = &downloads }, "{\"protocol\":3,\"store\":{\"archives\":[" ++
        "{\"url\":\"https://github.com/opentofu/terraform-provider-null/releases/download/v3.2.3/terraform-provider-null_3.2.3_linux_amd64.zip\",\"sha256\":\"" ++ null_sha ++ "\",\"format\":\"zip\",\"strip_components\":0,\"dest\":\"registry.opentofu.org/hashicorp/null/3.2.3/linux_amd64\"}," ++
        "{\"url\":\"https://providers.example.net/tf/v1/acme/thing/1.0.0/files/thing_linux_amd64.zip\",\"sha256\":\"" ++ thing_sha ++ "\",\"format\":\"zip\",\"strip_components\":0,\"dest\":\"example.com/acme/thing/1.0.0/linux_amd64\"}" ++
        "],\"files\":[],\"check\":true}}");
}

test "a package whose shasum is not a zh: hash of the lock is refused" {
    var responses = downloads;
    responses[1].body = "{\"os\":\"linux\",\"arch\":\"amd64\",\"download_url\":\"https://example.com/thing.zip\",\"shasum\":\"" ++ other_sha ++ "\"}";
    try expectError(.{ .round = 2, .responses = &responses }, "provider example.com/acme/thing 1.0.0: infra/live/.terraform.lock.hcl has no zh: hash for linux_amd64; run `tofu providers lock -platform=linux_amd64` (add every platform you build on) and commit the lock");
}

test "a 404 download endpoint means no build for the platform" {
    var responses = downloads;
    responses[0] = .{ .url = null_endpoint, .status = 404, .body = "{\"errors\":[\"Not Found\"]}" };
    try expectError(.{ .round = 2, .responses = &responses }, "provider registry.opentofu.org/hashicorp/null 3.2.3: the registry has no build for linux_amd64 (" ++ null_endpoint ++ " returned status 404)");
}

test "a failing or unusable service discovery names the host, URL and status" {
    var responses = discovery;
    responses[1].status = 503;
    try expectError(.{ .round = 1, .responses = &responses }, "host example.com: service discovery https://example.com/.well-known/terraform.json returned status 503");
    responses[1] = .{ .url = discovery[1].url, .status = 200, .body = "{\"modules.v1\":\"/v1/modules/\"}" };
    try expectError(.{ .round = 1, .responses = &responses }, "host example.com: service discovery https://example.com/.well-known/terraform.json has no providers.v1 service");
    responses[1].body = "<html>";
    try expectError(.{ .round = 1, .responses = &responses }, "host example.com: service discovery https://example.com/.well-known/terraform.json is not a valid discovery document");
}

test "a non-200 download endpoint names the provider, URL and status" {
    var responses = downloads;
    responses[1].status = 500;
    try expectError(.{ .round = 2, .responses = &responses }, "provider example.com/acme/thing 1.0.0: " ++ thing_endpoint ++ " returned status 500");
}

test "a request in store protocol 2 is refused naming its protocol" {
    try expectError(.{ .protocol = 2 }, "unsupported store protocol 2");
}

test "a store or check request with other than exactly one lock file is refused, naming those it was given" {
    const two = [_]Lockfile{ .{ .path = lock_path, .contents = lock_file }, .{ .path = "infra/dev/.terraform.lock.hcl", .contents = lock_file } };
    const message = "store \"terraform-providers\" takes exactly one lock file and was given 2: infra/live/.terraform.lock.hcl, infra/dev/.terraform.lock.hcl";
    try expectError(.{ .lockfiles = &two }, message);
    try expectError(.{ .lockfiles = &two, .request = "check" }, message);
    try expectError(.{ .lockfiles = &.{} }, "store \"terraform-providers\" takes exactly one lock file and was given 0");
}

test "an unsupported platform is an error naming it" {
    try expectError(.{ .os = "plan9" }, "unsupported platform: Terraform providers are not built for os \"plan9\"");
    try expectError(.{ .arch = "riscv64" }, "unsupported platform: Terraform providers are not built for arch \"riscv64\"");
}

test "an empty lock is an empty store without fetching" {
    try expectReply(.{ .lock = "# no providers\n" }, "{\"protocol\":3,\"store\":{\"archives\":[],\"files\":[],\"check\":false}}");
    try expectReply(.{ .lock = "", .request = "check" }, "{\"protocol\":3,\"ok\":true}");
}

test "a malformed lock fails with its path and line" {
    try expectError(.{ .lock = "provider \"x\" {\n" }, "infra/live/.terraform.lock.hcl:1: invalid provider address \"x\": expected <host>/<namespace>/<type>");
}

const null_files = [_]Entry{
    .{ .path = "registry.opentofu.org/hashicorp/null/3.2.3/darwin_arm64/LICENSE", .sha256 = "adc37366f403835c1470ab2df93d3837d4719372fc1ef8593d922e06f033f8b2" },
    .{ .path = "registry.opentofu.org/hashicorp/null/3.2.3/darwin_arm64/docs/index.md", .sha256 = "8dd291f2a8b59292fedb682e8a52258091212586f4c750f1fc8632665d33afdd" },
    .{ .path = "registry.opentofu.org/hashicorp/null/3.2.3/darwin_arm64/terraform-provider-null_v3.2.3_x5", .sha256 = "58eaf5a78d580f5dbd49d31a5b733094169b31bfdf49055b74bcac2877d8f58c", .executable = true },
};

const null_only = "provider \"registry.opentofu.org/hashicorp/null\" {\n  version = \"3.2.3\"\n  hashes = [\"" ++ null_h1 ++ "\", \"zh:" ++ null_sha ++ "\"]\n}\n";

test "the check round accepts a store whose h1 is in the lock" {
    try expectReply(.{ .request = "check", .lock = null_only, .os = "macos", .arch = "aarch64", .listing = &null_files }, "{\"protocol\":3,\"ok\":true}");
}

test "the check round refuses a store whose h1 is not in the lock" {
    var files = null_files;
    files[0].sha256 = "bdc37366f403835c1470ab2df93d3837d4719372fc1ef8593d922e06f033f8b2";
    try expectError(.{ .request = "check", .lock = null_only, .os = "macos", .arch = "aarch64", .listing = &files }, "provider registry.opentofu.org/hashicorp/null 3.2.3: infra/live/.terraform.lock.hcl has no h1: hash matching the darwin_arm64 package; run `tofu providers lock -platform=darwin_arm64` (add every platform you build on) and commit the lock");
    try expectError(.{ .request = "check", .lock = null_only, .listing = &null_files }, "provider registry.opentofu.org/hashicorp/null 3.2.3: the store has no files under registry.opentofu.org/hashicorp/null/3.2.3/linux_amd64");
}

test "url resolution follows RFC 3986" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = "https://h.example/a/b/c?q=1";
    try testing.expectEqualStrings("https://h.example/a/b/d", try store.resolveUrl(a, base, "d"));
    try testing.expectEqualStrings("https://h.example/a/d/", try store.resolveUrl(a, base, "../d/"));
    try testing.expectEqualStrings("https://h.example/x", try store.resolveUrl(a, base, "/x"));
    try testing.expectEqualStrings("https://o.example/y", try store.resolveUrl(a, base, "//o.example/y"));
    try testing.expectEqualStrings("http://o.example/z", try store.resolveUrl(a, base, "http://o.example/z"));
    try testing.expectEqualStrings("https://h.example/a/b/c?r=2", try store.resolveUrl(a, base, "?r=2"));
    try testing.expectEqualStrings("https://h.example/.well-known/v1/", try store.resolveUrl(a, "https://h.example/.well-known/terraform.json", "v1/"));
}

test "sindri_plugin announces the sync and store capabilities" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("{\"protocol\":1,\"capabilities\":{\"sync\":1,\"store\":3}}", try root.plugin(arena.allocator(), "{\"protocol\":1,\"request\":\"plugin\"}"));
    try testing.expectEqualStrings("{\"protocol\":1,\"error\":\"unknown request\"}", try root.plugin(arena.allocator(), "{\"protocol\":1,\"request\":\"resolve\"}"));
}

test "a provider host on the loopback interface is discovered over plain http" {
    const lock =
        \\provider "127.0.0.1:8443/acme/fake" {
        \\  version = "1.0.0"
        \\  hashes = ["zh:1111111111111111111111111111111111111111111111111111111111111111"]
        \\}
        \\provider "localhost/acme/other" {
        \\  version = "1.0.0"
        \\  hashes = ["zh:2222222222222222222222222222222222222222222222222222222222222222"]
        \\}
    ;
    try expectReply(.{ .lock = lock }, "{\"protocol\":3,\"fetch\":[\"http://127.0.0.1:8443/.well-known/terraform.json\",\"http://localhost/.well-known/terraform.json\"]}");
}
