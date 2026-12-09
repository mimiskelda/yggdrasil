const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const affected = @import("affected.zig");
const deps_map = @import("deps_map.zig");

const Pair = struct { path: []const u8, contents: []const u8 };

fn sum(a: Allocator, module: []const u8, version: []const u8, c: u8) ![]const u8 {
    var buf: [32]u8 = @splat(c);
    var out: [44]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &buf);
    return std.fmt.allocPrint(a, "{s} {s} h1:{s}\n", .{ module, version, out });
}

fn fileMap(a: Allocator, files: []const Pair) !deps_map.FileMap {
    var fm: deps_map.FileMap = .empty;
    for (files) |f| try fm.put(a, f.path, f.contents);
    return fm;
}

fn withMap(a: Allocator, files: []const Pair, dir: []const u8, packages: []const u8) ![]const Pair {
    var fm = try fileMap(a, files);
    var message: []const u8 = "";
    const r = try deps_map.root(a, &fm, dir, &message);
    const digest = (try deps_map.digest(a, &fm, dir, r.inputs)).?;
    const map = try std.fmt.allocPrint(a, "{{\"sindri_go_deps\":1,\"digest\":\"{s}\",\"inputs\":{f},\"platforms\":[\"linux/amd64\"],\"packages\":{s}}}\n", .{ &digest, std.json.fmt(r.inputs, .{}), packages });
    const map_path = if (dir.len == 0) deps_map.name else try std.mem.concat(a, u8, &.{ dir, "/", deps_map.name });
    var out: std.ArrayList(Pair) = .empty;
    try out.appendSlice(a, files);
    try out.append(a, .{ .path = map_path, .contents = map });
    return out.items;
}

const Request = struct {
    changed: []const []const u8,
    files: []const affected.FileEntry,
};

fn diff(a: Allocator, base: []const Pair, head: []const Pair) !Request {
    var paths: std.ArrayList([]const u8) = .empty;
    for (base) |f| try paths.append(a, f.path);
    for (head) |f| try paths.append(a, f.path);
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    var files: std.ArrayList(affected.FileEntry) = .empty;
    var changed: std.ArrayList([]const u8) = .empty;
    for (paths.items, 0..) |p, i| {
        if (i > 0 and std.mem.eql(u8, paths.items[i - 1], p)) continue;
        const b = find(base, p);
        const h = find(head, p);
        if (b != null and h != null and std.mem.eql(u8, b.?, h.?)) {
            try files.append(a, .{ .path = p, .kind = "unchanged", .head = h });
            continue;
        }
        try changed.append(a, p);
        try files.append(a, .{ .path = p, .kind = if (b == null) "added" else if (h == null) "deleted" else "modified", .base = b, .head = h });
    }
    return .{ .changed = changed.items, .files = files.items };
}

fn find(files: []const Pair, p: []const u8) ?[]const u8 {
    for (files) |f| {
        if (std.mem.eql(u8, f.path, p)) return f.contents;
    }
    return null;
}

fn decide(a: Allocator, base: []const Pair, head: []const Pair, targets: []const affected.Candidate) !affected.Decision {
    const req = try diff(a, base, head);
    return affected.decide(a, req.changed, req.files, targets);
}

fn expectTargets(decision: affected.Decision, expected: []const []const u8) !void {
    switch (decision) {
        .global => |reason| {
            std.debug.print("unexpected global: {s}\n", .{reason});
            return error.TestUnexpectedResult;
        },
        .targets => |labels| try testing.expectEqualDeep(expected, labels),
    }
}

fn expectGlobal(decision: affected.Decision, needle: []const u8) !void {
    switch (decision) {
        .global => |reason| if (std.mem.find(u8, reason, needle) == null) {
            std.debug.print("global reason: {s}\n", .{reason});
            return error.TestUnexpectedResult;
        },
        .targets => return error.TestUnexpectedResult,
    }
}

const single_reads = &[_][]const u8{ "go.mod", "go.sum" };

fn singleTargets() []const affected.Candidate {
    return &.{
        .{ .label = "//:go-deps-check", .package = "", .rule = "go_deps_check", .reads = single_reads },
        .{ .label = "//:go-workspace", .package = "", .rule = "go_workspace", .reads = single_reads },
        .{ .label = "//apps/a:a", .package = "apps/a", .rule = "go_binary", .reads = single_reads },
        .{ .label = "//apps/a:test", .package = "apps/a", .rule = "go_test", .reads = single_reads },
        .{ .label = "//apps/b:b", .package = "apps/b", .rule = "go_binary", .reads = single_reads },
        .{ .label = "//apps/b:vet", .package = "apps/b", .rule = "go_vet", .reads = single_reads },
        .{ .label = "//libs/greet:greet", .package = "libs/greet", .rule = "go_library", .reads = single_reads },
        .{ .label = "//libs/greet:test", .package = "libs/greet", .rule = "go_test", .reads = single_reads },
    };
}

const base_mod = "module example.com/mono\n\ngo 1.23\n\nrequire (\n\tgolang.org/x/text v0.3.0\n\trsc.io/quote/v3 v3.1.0\n)\n";

fn singleBase(a: Allocator) ![]const Pair {
    const go_sum = try std.mem.concat(a, u8, &.{
        try sum(a, "golang.org/x/text", "v0.3.0", 1),
        try sum(a, "rsc.io/quote/v3", "v3.1.0", 2),
        try sum(a, "rsc.io/sampler", "v1.3.0", 3),
    });
    return withMap(a, &.{
        .{ .path = "go.mod", .contents = base_mod },
        .{ .path = "go.sum", .contents = go_sum },
    }, "",
        \\{"apps/a":{"build":["golang.org/x/text@v0.3.0","rsc.io/quote/v3@v3.1.0","rsc.io/sampler@v1.3.0"],"test":["golang.org/x/text@v0.3.0","rsc.io/quote/v3@v3.1.0","rsc.io/sampler@v1.3.0"]},
        \\ "apps/b":{"build":[],"test":[]},
        \\ "libs/greet":{"build":["golang.org/x/text@v0.3.0"],"test":["golang.org/x/text@v0.3.0"]}}
    );
}

test "a module bump names exactly the packages that use it, directly or transitively" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try singleBase(a);
    const go_sum = try std.mem.concat(a, u8, &.{
        try sum(a, "golang.org/x/text", "v0.3.8", 4),
        try sum(a, "rsc.io/quote/v3", "v3.1.0", 2),
        try sum(a, "rsc.io/sampler", "v1.3.0", 3),
    });
    const head = try withMap(a, &.{
        .{ .path = "go.mod", .contents = try std.mem.replaceOwned(u8, a, base_mod, "v0.3.0", "v0.3.8") },
        .{ .path = "go.sum", .contents = go_sum },
    }, "",
        \\{"apps/a":{"build":["golang.org/x/text@v0.3.8","rsc.io/quote/v3@v3.1.0","rsc.io/sampler@v1.3.0"],"test":["golang.org/x/text@v0.3.8","rsc.io/quote/v3@v3.1.0","rsc.io/sampler@v1.3.0"]},
        \\ "apps/b":{"build":[],"test":[]},
        \\ "libs/greet":{"build":["golang.org/x/text@v0.3.8"],"test":["golang.org/x/text@v0.3.8"]}}
    );
    try expectTargets(try decide(a, base, head, singleTargets()), &.{ "//:go-deps-check", "//apps/a:a", "//apps/a:test", "//libs/greet:greet", "//libs/greet:test" });
}

test "a go.sum change with unchanged dependency sets names no Go target" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try singleBase(a);
    var head_files: std.ArrayList(Pair) = .empty;
    for (base) |f| {
        if (std.mem.eql(u8, f.path, deps_map.name)) continue;
        try head_files.append(a, if (std.mem.eql(u8, f.path, "go.sum")) .{ .path = f.path, .contents = try std.mem.concat(a, u8, &.{ f.contents, try sum(a, "example.com/unused", "v1.0.0", 9) }) } else f);
    }
    const head = try withMap(a, head_files.items, "", "{\"apps/a\":{\"build\":[\"golang.org/x/text@v0.3.0\",\"rsc.io/quote/v3@v3.1.0\",\"rsc.io/sampler@v1.3.0\"],\"test\":[\"golang.org/x/text@v0.3.0\",\"rsc.io/quote/v3@v3.1.0\",\"rsc.io/sampler@v1.3.0\"]},\"apps/b\":{\"build\":[],\"test\":[]},\"libs/greet\":{\"build\":[\"golang.org/x/text@v0.3.0\"],\"test\":[\"golang.org/x/text@v0.3.0\"]}}");
    try expectTargets(try decide(a, base, head, singleTargets()), &.{"//:go-deps-check"});
}

test "a changed go.sum hash of a module in a package's set names that package" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try singleBase(a);
    const packages = find(base, deps_map.name).?;
    const start = std.mem.find(u8, packages, "\"packages\":").? + "\"packages\":".len;
    const go_sum = try std.mem.concat(a, u8, &.{
        try sum(a, "golang.org/x/text", "v0.3.0", 1),
        try sum(a, "rsc.io/quote/v3", "v3.1.0", 2),
        try sum(a, "rsc.io/sampler", "v1.3.0", 7),
    });
    const head = try withMap(a, &.{
        .{ .path = "go.mod", .contents = base_mod },
        .{ .path = "go.sum", .contents = go_sum },
    }, "", packages[start .. packages.len - 2]);
    try expectTargets(try decide(a, base, head, singleTargets()), &.{ "//:go-deps-check", "//apps/a:a", "//apps/a:test" });
}

test "a stale or missing map falls back to global" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try singleBase(a);
    var stale: std.ArrayList(Pair) = .empty;
    var missing: std.ArrayList(Pair) = .empty;
    for (base) |f| {
        const changed: Pair = if (std.mem.eql(u8, f.path, "go.sum")) .{ .path = f.path, .contents = try std.mem.concat(a, u8, &.{ f.contents, try sum(a, "example.com/new", "v1.0.0", 5) }) } else f;
        try stale.append(a, changed);
        if (!std.mem.eql(u8, f.path, deps_map.name)) try missing.append(a, changed);
    }
    try expectGlobal(try decide(a, base, stale.items, singleTargets()), "sindri-go-deps.json at head: it is stale");
    try expectGlobal(try decide(a, base, missing.items, singleTargets()), "sindri-go-deps.json at head: the map does not exist");
}

test "without any map every changed file is uncovered and its readers are kept" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = [_]Pair{ .{ .path = "go.mod", .contents = base_mod }, .{ .path = "go.sum", .contents = "" } };
    const head = [_]Pair{ .{ .path = "go.mod", .contents = base_mod }, .{ .path = "go.sum", .contents = try sum(a, "x.org/y", "v1.0.0", 1) } };
    try expectTargets(try decide(a, &base, &head, singleTargets()), &.{ "//:go-deps-check", "//apps/a:a", "//apps/a:test", "//apps/b:b", "//apps/b:vet", "//libs/greet:greet", "//libs/greet:test" });
}

test "an uncovered changed go.sum keeps its readers while covered changes narrow" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var base: std.ArrayList(Pair) = .empty;
    try base.appendSlice(a, try singleBase(a));
    try base.append(a, .{ .path = "tools/go.mod", .contents = "module example.com/tools\n" });
    try base.append(a, .{ .path = "tools/go.sum", .contents = "" });
    var head: std.ArrayList(Pair) = .empty;
    for (base.items) |f| try head.append(a, if (std.mem.eql(u8, f.path, "tools/go.sum")) .{ .path = f.path, .contents = try sum(a, "x.org/y", "v1.0.0", 1) } else f);
    const tools_reads = &[_][]const u8{"tools/go.sum"};
    try expectTargets(try decide(a, base.items, head.items, &.{
        .{ .label = "//apps/a:a", .package = "apps/a", .rule = "go_binary", .reads = single_reads },
        .{ .label = "//tools:tools", .package = "tools", .rule = "go_binary", .reads = tools_reads },
        .{ .label = "//tools:go-workspace", .package = "tools", .rule = "go_workspace", .reads = tools_reads },
    }), &.{"//tools:tools"});
}

const work_reads = &[_][]const u8{ "app/go.mod", "app/go.sum", "go.work", "greet/go.mod" };

fn workTargets() []const affected.Candidate {
    return &.{
        .{ .label = "//:go-workspace", .package = "", .rule = "go_workspace", .reads = work_reads },
        .{ .label = "//app:app", .package = "app", .rule = "go_binary", .reads = work_reads },
        .{ .label = "//app/cmd/tool:tool", .package = "app/cmd/tool", .rule = "go_binary", .reads = work_reads },
        .{ .label = "//greet:greet", .package = "greet", .rule = "go_library", .reads = work_reads },
        .{ .label = "//greet:vet", .package = "greet", .rule = "go_vet", .reads = work_reads },
    };
}

const work_mod = "module example.com/app\n\ngo 1.23\n\nrequire rsc.io/quote/v3 v3.1.0\n";
const greet_mod = "module example.com/greet\n\ngo 1.23\n";
const work_file = "go 1.23\n\nuse (\n\t./app\n\t./greet\n)\n";
const work_packages = "{\"app\":{\"build\":[\"rsc.io/quote/v3@v3.1.0\"],\"test\":[\"rsc.io/quote/v3@v3.1.0\"]},\"app/cmd/tool\":{\"build\":[],\"test\":[]},\"greet\":{\"build\":[],\"test\":[]}}";

fn workSide(a: Allocator, work: []const u8, app_mod: []const u8, app_sum: []const u8, greet: []const u8, packages: []const u8) ![]const Pair {
    return withMap(a, &.{
        .{ .path = "go.work", .contents = work },
        .{ .path = "app/go.mod", .contents = app_mod },
        .{ .path = "app/go.sum", .contents = app_sum },
        .{ .path = "greet/go.mod", .contents = greet },
    }, "", packages);
}

test "go.work: a change to one module's pins narrows to the packages whose sets changed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try workSide(a, work_file, work_mod, try sum(a, "rsc.io/quote/v3", "v3.1.0", 1), greet_mod, work_packages);
    const head = try workSide(a, work_file, try std.mem.replaceOwned(u8, a, work_mod, "v3.1.0", "v3.2.0"), try sum(a, "rsc.io/quote/v3", "v3.2.0", 2), greet_mod, try std.mem.replaceOwned(u8, a, work_packages, "v3.1.0", "v3.2.0"));
    try expectTargets(try decide(a, base, head, workTargets()), &.{"//app:app"});
}

test "go.work: a go directive change names every package of that module and only that module" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app_sum = try sum(a, "rsc.io/quote/v3", "v3.1.0", 1);
    const base = try workSide(a, work_file, work_mod, app_sum, greet_mod, work_packages);
    const app_bumped = try workSide(a, work_file, try std.mem.replaceOwned(u8, a, work_mod, "go 1.23", "go 1.24"), app_sum, greet_mod, work_packages);
    try expectTargets(try decide(a, base, app_bumped, workTargets()), &.{ "//app/cmd/tool:tool", "//app:app" });
    const greet_bumped = try workSide(a, work_file, work_mod, app_sum, "module example.com/greet\n\ngo 1.24\n", work_packages);
    try expectTargets(try decide(a, base, greet_bumped, workTargets()), &.{ "//greet:greet", "//greet:vet" });
    const work_bumped = try workSide(a, "go 1.24\n\nuse (\n\t./app\n\t./greet\n)\n", work_mod, app_sum, greet_mod, work_packages);
    try expectTargets(try decide(a, base, work_bumped, workTargets()), &.{ "//app/cmd/tool:tool", "//app:app", "//greet:greet", "//greet:vet" });
}

test "the digest is sha256 over path, NUL, the file's sha256 hex and a newline per sorted input" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fm = try fileMap(a, &.{
        .{ .path = "svc/go.sum", .contents = "rsc.io/quote/v3 v3.1.0 h1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\n" },
        .{ .path = "svc/go.mod", .contents = "module example.com/m\n" },
    });
    const digest = (try deps_map.digest(a, &fm, "svc", &.{ "go.sum", "go.mod" })).?;
    try testing.expectEqualStrings("afea92d04e174fef8f512fb12a2b5160dd46145f763ea6eeeb7df7b1c1ced9c5", &digest);
    try testing.expectEqual(null, try deps_map.digest(a, &fm, "svc", &.{"go.work"}));
}

test "the affected files request names the map and the Go lock files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "{\"protocol\":1,\"files\":[\"**/sindri-go-deps.json\",\"**/go.mod\",\"**/go.sum\",\"**/go.work\",\"**/go.work.sum\"]}",
        try affected.respond(a, "{\"protocol\":1,\"request\":\"files\",\"changed\":[{\"path\":\"go.sum\",\"kind\":\"modified\"}]}"),
    );
    try testing.expectEqualStrings(
        "{\"protocol\":1,\"targets\":[\"//x:y\"]}",
        try affected.respond(a, "{\"protocol\":1,\"request\":\"affected\",\"changed\":[{\"path\":\"go.sum\",\"kind\":\"modified\"}],\"files\":[{\"path\":\"go.sum\",\"kind\":\"modified\",\"base\":\"\",\"head\":\"\"}],\"targets\":[{\"label\":\"//x:y\",\"package\":\"x\",\"rule\":\"go_test\",\"srcs\":[],\"reads\":[\"go.sum\"]},{\"label\":\"//:go-workspace\",\"package\":\"\",\"rule\":\"go_workspace\",\"srcs\":[\"go.sum\"],\"reads\":[\"go.sum\"]}]}"),
    );
    try testing.expectEqualStrings("{\"protocol\":1,\"error\":\"malformed affected request\"}", try affected.respond(a, "{"));
}

fn replaced(a: Allocator, files: []const Pair, p: []const u8, contents: ?[]const u8) ![]const Pair {
    var out: std.ArrayList(Pair) = .empty;
    for (files) |f| {
        if (!std.mem.eql(u8, f.path, p)) {
            try out.append(a, f);
        } else if (contents) |c| try out.append(a, .{ .path = p, .contents = c });
    }
    return out.items;
}

fn singleGoSum(a: Allocator) ![]const u8 {
    return std.mem.concat(a, u8, &.{
        try sum(a, "golang.org/x/text", "v0.3.0", 1),
        try sum(a, "rsc.io/quote/v3", "v3.1.0", 2),
        try sum(a, "rsc.io/sampler", "v1.3.0", 3),
    });
}

test "an unreadable, unsupported or mismatched map at either side falls back to global" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try singleBase(a);
    const head = try replaced(a, base, "go.sum", try std.mem.concat(a, u8, &.{ try singleGoSum(a), try sum(a, "x.org/y", "v1.0.0", 8) }));
    try expectGlobal(try decide(a, base, try replaced(a, head, deps_map.name, "{not json"), singleTargets()), "sindri-go-deps.json at head: the map cannot be read: it is not valid JSON");
    const v2 = try std.mem.replaceOwned(u8, a, find(base, deps_map.name).?, "\"sindri_go_deps\":1", "\"sindri_go_deps\":2");
    try expectGlobal(try decide(a, base, try replaced(a, head, deps_map.name, v2), singleTargets()), "at head: the map cannot be read: it has \"sindri_go_deps\" 2, not 1");
    const fewer = try std.mem.replaceOwned(u8, a, find(base, deps_map.name).?, "\"inputs\":[\"go.mod\",\"go.sum\"]", "\"inputs\":[\"go.mod\"]");
    try expectGlobal(try decide(a, base, try replaced(a, head, deps_map.name, fewer), singleTargets()), "at head: its inputs are not the lock inputs go.mod, go.sum");
    try expectGlobal(try decide(a, try replaced(a, base, deps_map.name, null), base, singleTargets()), "sindri-go-deps.json at base: the map does not exist");
    const stale_base = try replaced(a, base, "go.sum", try std.mem.concat(a, u8, &.{ try singleGoSum(a), try sum(a, "x.org/z", "v1.0.0", 9) }));
    try expectGlobal(try decide(a, stale_base, base, singleTargets()), "sindri-go-deps.json at base: it is stale");
}

const packages_json = "{{\"apps/a\":{{\"build\":[{s}],\"test\":[{s}]}},\"apps/b\":{{\"build\":[{s}],\"test\":[{s}]}},\"libs/greet\":{{\"build\":[],\"test\":[]}}}}";

test "a change to the test closure only names go_test and go_vet, not the library or binary" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_]Pair{ .{ .path = "go.mod", .contents = base_mod }, .{ .path = "go.sum", .contents = try singleGoSum(a) } };
    const head_files = [_]Pair{ .{ .path = "go.mod", .contents = base_mod }, .{ .path = "go.sum", .contents = try std.mem.concat(a, u8, &.{ try singleGoSum(a), try sum(a, "github.com/google/go-cmp", "v0.6.0", 4) }) } };
    const q = "\"rsc.io/quote/v3@v3.1.0\"";
    const base = try withMap(a, &files, "", try std.fmt.allocPrint(a, packages_json, .{ q, q, "", "" }));
    const head = try withMap(a, &head_files, "", try std.fmt.allocPrint(a, packages_json, .{ q, q ++ ",\"github.com/google/go-cmp@v0.6.0\"", "", "" }));
    try expectTargets(try decide(a, base, head, singleTargets()), &.{ "//:go-deps-check", "//apps/a:test" });
}

test "a replacement module's go.sum hash change names the packages using it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mod = "module example.com/mono\n\nrequire example.com/old v1.0.0\n\nreplace example.com/old v1.0.0 => example.com/new v1.2.0\n";
    const entry = "\"example.com/old@v1.0.0=>example.com/new@v1.2.0\"";
    const pkgs = try std.fmt.allocPrint(a, packages_json, .{ "", "", entry, entry });
    const base = try withMap(a, &.{ .{ .path = "go.mod", .contents = mod }, .{ .path = "go.sum", .contents = try sum(a, "example.com/new", "v1.2.0", 1) } }, "", pkgs);
    const head = try withMap(a, &.{ .{ .path = "go.mod", .contents = mod }, .{ .path = "go.sum", .contents = try sum(a, "example.com/new", "v1.2.0", 2) } }, "", pkgs);
    try expectTargets(try decide(a, base, head, singleTargets()), &.{ "//:go-deps-check", "//apps/b:b", "//apps/b:vet" });
}

test "a local directory replacement whose go.mod directives change names the packages using it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mod = "module example.com/mono\n\nrequire example.com/lib v0.0.0\n\nreplace example.com/lib => ./libs/local\n";
    const entry = "\"example.com/lib@v0.0.0=>dir:libs/local\"";
    const pkgs = try std.fmt.allocPrint(a, packages_json, .{ "", "", entry, entry });
    const reads = &[_][]const u8{"libs/local/go.mod"};
    const targets = [_]affected.Candidate{
        .{ .label = "//apps/a:a", .package = "apps/a", .rule = "go_binary", .reads = reads },
        .{ .label = "//apps/b:b", .package = "apps/b", .rule = "go_binary", .reads = reads },
    };
    const base = try withMap(a, &.{ .{ .path = "go.mod", .contents = mod }, .{ .path = "libs/local/go.mod", .contents = "module example.com/lib\n\ngo 1.22\n" } }, "", pkgs);
    const head = try withMap(a, &.{ .{ .path = "go.mod", .contents = mod }, .{ .path = "libs/local/go.mod", .contents = "module example.com/lib\n\ngo 1.23\n" } }, "", pkgs);
    try expectTargets(try decide(a, base, head, &targets), &.{"//apps/b:b"});
    const required = try withMap(a, &.{ .{ .path = "go.mod", .contents = mod }, .{ .path = "libs/local/go.mod", .contents = "module example.com/lib\n\ngo 1.22\n\nrequire x.org/y v1.0.0\n" } }, "", pkgs);
    try expectTargets(try decide(a, base, required, &targets), &.{});
}

test "an exclude that changes no set names nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try singleBase(a);
    const start = std.mem.find(u8, find(base, deps_map.name).?, "\"packages\":").? + "\"packages\":".len;
    const pkgs = find(base, deps_map.name).?[start .. find(base, deps_map.name).?.len - 2];
    const head = try withMap(a, &.{
        .{ .path = "go.mod", .contents = try std.mem.concat(a, u8, &.{ base_mod, "\nexclude rsc.io/sampler v1.99.99\n" }) },
        .{ .path = "go.sum", .contents = try singleGoSum(a) },
    }, "", pkgs);
    try expectTargets(try decide(a, base, head, singleTargets()), &.{"//:go-deps-check"});
}

test "go.work: a new use module names only its packages" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app_sum = try sum(a, "rsc.io/quote/v3", "v3.1.0", 1);
    const base = try workSide(a, work_file, work_mod, app_sum, greet_mod, work_packages);
    var head_files: std.ArrayList(Pair) = .empty;
    try head_files.appendSlice(a, &.{
        .{ .path = "go.work", .contents = "go 1.23\n\nuse (\n\t./app\n\t./extra\n\t./greet\n)\n" },
        .{ .path = "app/go.mod", .contents = work_mod },
        .{ .path = "app/go.sum", .contents = app_sum },
        .{ .path = "extra/go.mod", .contents = "module example.com/extra\n\ngo 1.23\n" },
        .{ .path = "greet/go.mod", .contents = greet_mod },
    });
    const head = try withMap(a, head_files.items, "", "{\"app\":{\"build\":[\"rsc.io/quote/v3@v3.1.0\"],\"test\":[\"rsc.io/quote/v3@v3.1.0\"]},\"app/cmd/tool\":{\"build\":[],\"test\":[]},\"extra\":{\"build\":[],\"test\":[]},\"greet\":{\"build\":[],\"test\":[]}}");
    const reads = &[_][]const u8{ "go.work", "extra/go.mod" };
    try expectTargets(try decide(a, base, head, &.{
        .{ .label = "//app:app", .package = "app", .rule = "go_binary", .reads = reads },
        .{ .label = "//extra:extra", .package = "extra", .rule = "go_library", .reads = reads },
        .{ .label = "//greet:greet", .package = "greet", .rule = "go_library", .reads = reads },
    }), &.{"//extra:extra"});
}

test "the root package is keyed \".\", and a package missing from the map is named" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_]Pair{ .{ .path = "go.mod", .contents = base_mod }, .{ .path = "go.sum", .contents = try singleGoSum(a) } };
    const head_files = [_]Pair{ .{ .path = "go.mod", .contents = base_mod }, .{ .path = "go.sum", .contents = try std.mem.concat(a, u8, &.{ try singleGoSum(a), try sum(a, "x.org/y", "v1.0.0", 4) }) } };
    const base = try withMap(a, &files, "", "{\".\":{\"build\":[],\"test\":[]},\"lib\":{\"build\":[],\"test\":[]}}");
    const head = try withMap(a, &head_files, "", "{\".\":{\"build\":[\"x.org/y@v1.0.0\"],\"test\":[\"x.org/y@v1.0.0\"]},\"lib\":{\"build\":[],\"test\":[]}}");
    try expectTargets(try decide(a, base, head, &.{
        .{ .label = "//:mono", .package = "", .rule = "go_binary", .reads = single_reads },
        .{ .label = "//lib:lib", .package = "lib", .rule = "go_library", .reads = single_reads },
        .{ .label = "//new:new", .package = "new", .rule = "go_library", .reads = single_reads },
    }), &.{ "//:mono", "//new:new" });
}

test "go.work: a package that moves to another module is named" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const app_sum = try sum(a, "rsc.io/quote/v3", "v3.1.0", 1);
    const base = try workSide(a, work_file, work_mod, app_sum, greet_mod, work_packages);
    const head = try withMap(a, &.{
        .{ .path = "go.work", .contents = "go 1.23\n\nuse (\n\t./app\n\t./app/cmd/tool\n\t./greet\n)\n" },
        .{ .path = "app/go.mod", .contents = work_mod },
        .{ .path = "app/go.sum", .contents = app_sum },
        .{ .path = "app/cmd/tool/go.mod", .contents = "module example.com/tool\n\ngo 1.23\n" },
        .{ .path = "greet/go.mod", .contents = greet_mod },
    }, "", work_packages);
    const reads = &[_][]const u8{ "go.work", "app/cmd/tool/go.mod" };
    try expectTargets(try decide(a, base, head, &.{
        .{ .label = "//app/cmd/tool:tool", .package = "app/cmd/tool", .rule = "go_binary", .reads = reads },
        .{ .label = "//app:app", .package = "app", .rule = "go_binary", .reads = reads },
    }), &.{"//app/cmd/tool:tool"});
}

test "identical pins repeated across go.sum files are not a change" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = try sum(a, "rsc.io/quote/v3", "v3.1.0", 1);
    const pkgs = "{\"app\":{\"build\":[\"rsc.io/quote/v3@v3.1.0\"],\"test\":[\"rsc.io/quote/v3@v3.1.0\"]},\"greet\":{\"build\":[\"rsc.io/quote/v3@v3.1.0\"],\"test\":[\"rsc.io/quote/v3@v3.1.0\"]}}";
    const base = try withMap(a, &.{
        .{ .path = "go.work", .contents = work_file },
        .{ .path = "app/go.mod", .contents = work_mod },
        .{ .path = "app/go.sum", .contents = line },
        .{ .path = "greet/go.mod", .contents = greet_mod },
    }, "", pkgs);
    const head = try withMap(a, &.{
        .{ .path = "go.work", .contents = work_file },
        .{ .path = "app/go.mod", .contents = work_mod },
        .{ .path = "app/go.sum", .contents = line },
        .{ .path = "greet/go.mod", .contents = greet_mod },
        .{ .path = "greet/go.sum", .contents = line },
    }, "", pkgs);
    const reads = &[_][]const u8{"greet/go.sum"};
    try expectTargets(try decide(a, base, head, &.{
        .{ .label = "//app:app", .package = "app", .rule = "go_binary", .reads = reads },
        .{ .label = "//greet:greet", .package = "greet", .rule = "go_library", .reads = reads },
    }), &.{});
}
