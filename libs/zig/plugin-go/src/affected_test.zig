const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const affected = @import("affected.zig");

const Pair = struct { path: []const u8, contents: []const u8 };

fn h1(a: Allocator, seed: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(seed, &digest, .{});
    var out: [44]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return std.fmt.allocPrint(a, "h1:{s}", .{out});
}

fn pins(a: Allocator, modules: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (modules) |m| {
        const mod, const version = std.mem.cut(u8, m, "@").?;
        try out.print(a, "{s} {s} {s}\n{s} {s}/go.mod {s}\n", .{ mod, version, try h1(a, m), mod, version, try h1(a, try std.mem.concat(a, u8, &.{ m, "/go.mod" })) });
    }
    return out.items;
}

const Module = struct {
    at: []const u8,
    go: []const u8 = "1.21",
    requires: []const []const u8 = &.{},
    packages: []const Pair = &.{},
    zip: bool = true,
};

fn storeFiles(a: Allocator, modules: []const Module) ![]const Pair {
    var out: std.ArrayList(Pair) = .empty;
    for (modules) |m| {
        const mod, const version = std.mem.cut(u8, m.at, "@").?;
        var gomod: std.ArrayList(u8) = .empty;
        try gomod.print(a, "module {s}\n", .{mod});
        if (m.go.len > 0) try gomod.print(a, "\ngo {s}\n", .{m.go});
        for (m.requires) |r| {
            const rp, const rv = std.mem.cut(u8, r, "@").?;
            try gomod.print(a, "\nrequire {s} {s}\n", .{ rp, rv });
        }
        try out.append(a, .{ .path = try std.fmt.allocPrint(a, "cache/download/{s}/@v/{s}.mod", .{ mod, version }), .contents = gomod.items });
        if (!m.zip) continue;
        try out.append(a, .{ .path = try std.fmt.allocPrint(a, "cache/download/{s}/@v/{s}.ziphash", .{ mod, version }), .contents = try h1(a, m.at) });
        for (m.packages) |p| try out.append(a, .{ .path = try std.fmt.allocPrint(a, "{s}/{s}", .{ m.at, p.path }), .contents = p.contents });
    }
    return out.items;
}

const Outcome = struct {
    json: std.json.Value,
    rounds: usize,
};

fn listMatches(a: Allocator, store: []const Pair, pattern: []const u8, files: *std.StringArrayHashMapUnmanaged([]const u8)) !bool {
    const slash = std.mem.findScalarLast(u8, pattern, '/');
    const dir = if (slash) |i| pattern[0..i] else "";
    const last = if (slash) |i| pattern[i + 1 ..] else pattern;
    if (std.mem.findAny(u8, last, "*?[") == null) {
        for (store) |f| if (std.mem.eql(u8, f.path, pattern)) {
            try files.put(a, f.path, f.contents);
            return true;
        };
        return false;
    }
    const suffix = std.mem.cutPrefix(u8, last, "*").?;
    var dir_exists = false;
    for (store) |f| {
        if (std.mem.startsWith(u8, f.path, dir) and f.path.len > dir.len and f.path[dir.len] == '/') dir_exists = true;
        const fdir = f.path[0 .. std.mem.findScalarLast(u8, f.path, '/') orelse 0];
        if (!std.mem.eql(u8, fdir, dir)) continue;
        if (std.mem.endsWith(u8, f.path, suffix)) try files.put(a, f.path, f.contents);
    }
    return dir_exists;
}

fn run(a: Allocator, base: []const Pair, head: []const Pair, store: []const Pair, targets: []const affected.Candidate) !Outcome {
    var paths: std.ArrayList([]const u8) = .empty;
    for (base) |f| try paths.append(a, f.path);
    for (head) |f| try paths.append(a, f.path);
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    var files: std.ArrayList(affected.FileEntry) = .empty;
    var changed: std.ArrayList(affected.Changed) = .empty;
    for (paths.items, 0..) |p, i| {
        if (i > 0 and std.mem.eql(u8, paths.items[i - 1], p)) continue;
        const b = find(base, p);
        const h = find(head, p);
        if (b != null and h != null and std.mem.eql(u8, b.?, h.?)) {
            try files.append(a, .{ .path = p, .kind = "unchanged", .head = h });
            continue;
        }
        const kind = if (b == null) "added" else if (h == null) "deleted" else "modified";
        try changed.append(a, .{ .path = p, .kind = kind });
        try files.append(a, .{ .path = p, .kind = kind, .base = b, .head = h });
    }
    var lockfiles: std.ArrayList([]const u8) = .empty;
    for (head) |f| {
        if (std.mem.endsWith(u8, f.path, "go.sum")) try lockfiles.append(a, f.path);
    }
    const stores = [_]affected.StoreDecl{.{ .label = "//:go-workspace", .lockfiles = lockfiles.items }};

    var state: ?std.json.Value = null;
    var store_reply: ?std.json.Value = null;
    var round: usize = 0;
    while (round < 64) : (round += 1) {
        var out: std.Io.Writer.Allocating = .init(a);
        var jws: std.json.Stringify = .{ .writer = &out.writer };
        try jws.write(.{ .protocol = 3, .request = "affected", .round = round, .changed = changed.items, .files = files.items, .stores = stores, .targets = targets, .state = state, .store = store_reply });
        const reply = try std.json.parseFromSliceLeaky(std.json.Value, a, try affected.respond(a, out.written()), .{});
        const read = reply.object.get("read") orelse return .{ .json = reply, .rounds = round };
        state = reply.object.get("state");
        var matched: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
        var missing: std.ArrayList(std.json.Value) = .empty;
        for (read.object.get("paths").?.array.items) |p| {
            if (!try listMatches(a, store, p.string, &matched)) try missing.append(a, p);
        }
        var file_values: std.json.Array = .init(a);
        for (matched.keys(), matched.values()) |k, v| {
            var obj: std.json.ObjectMap = .empty;
            try obj.put(a, "path", .{ .string = k });
            try obj.put(a, "contents", .{ .string = v });
            try file_values.append(.{ .object = obj });
        }
        var sr: std.json.ObjectMap = .empty;
        try sr.put(a, "label", read.object.get("store").?);
        try sr.put(a, "files", .{ .array = file_values });
        try sr.put(a, "missing", .{ .array = .fromOwnedSlice(a, missing.items) });
        store_reply = .{ .object = sr };
    }
    return error.TooManyRounds;
}

fn find(files: []const Pair, p: []const u8) ?[]const u8 {
    for (files) |f| if (std.mem.eql(u8, f.path, p)) return f.contents;
    return null;
}

fn expectTargets(o: Outcome, expected: []const []const u8) !void {
    if (o.json.object.get("global")) |why| {
        std.debug.print("unexpected global: {s}\n", .{why.string});
        return error.TestUnexpectedResult;
    }
    if (o.json.object.get("error")) |why| {
        std.debug.print("unexpected error: {s}\n", .{why.string});
        return error.TestUnexpectedResult;
    }
    const got = o.json.object.get("targets").?.array.items;
    var labels: std.ArrayList([]const u8) = .empty;
    for (got) |g| try labels.append(testing.allocator, g.string);
    defer labels.deinit(testing.allocator);
    try testing.expectEqualDeep(expected, labels.items);
}

fn expectGlobal(o: Outcome, needle: []const u8) !void {
    const why = (o.json.object.get("global") orelse return error.TestUnexpectedResult).string;
    if (std.mem.find(u8, why, needle) == null) {
        std.debug.print("global reason: {s}\n", .{why});
        return error.TestUnexpectedResult;
    }
}

const root_reads = &[_][]const u8{ "go.mod", "go.sum" };

const single_targets = [_]affected.Candidate{
    .{ .label = "//:go-workspace", .package = "", .rule = "go_workspace", .reads = root_reads },
    .{ .label = "//:rsc.io_quote_v3", .package = "", .rule = "go_third_party", .reads = root_reads },
    .{ .label = "//:lock-digest", .package = "", .rule = "genrule", .reads = &.{"go.sum"} },
    .{ .label = "//apps/a:a", .package = "apps/a", .rule = "go_binary", .reads = root_reads },
    .{ .label = "//apps/a:test", .package = "apps/a", .rule = "go_test", .reads = root_reads },
    .{ .label = "//apps/b:b", .package = "apps/b", .rule = "go_binary", .reads = root_reads },
    .{ .label = "//apps/b:vet", .package = "apps/b", .rule = "go_vet", .reads = root_reads },
    .{ .label = "//apps/c:c", .package = "apps/c", .rule = "go_library", .reads = root_reads },
    .{ .label = "//apps/c:test", .package = "apps/c", .rule = "go_test", .reads = root_reads },
    .{ .label = "//libs/s:s", .package = "libs/s", .rule = "go_library", .reads = root_reads },
};

const Single = struct {
    m1: []const u8 = "v1.0.0",
    m3: []const u8 = "v1.0.0",
    go: []const u8 = "1.24",
    extra_sum: []const []const u8 = &.{},
    replace: []const u8 = "",
};

fn single(a: Allocator, s: Single) ![]Pair {
    const m1 = try std.mem.concat(a, u8, &.{ "example.com/m1@", s.m1 });
    const m3 = try std.mem.concat(a, u8, &.{ "example.com/m3@", s.m3 });
    var mods: std.ArrayList([]const u8) = .empty;
    try mods.appendSlice(a, &.{ m1, "example.com/m2@v1.0.0", m3, "example.com/m4@v1.0.0" });
    try mods.appendSlice(a, s.extra_sum);
    return a.dupe(Pair, &.{
        .{ .path = "go.mod", .contents = try std.fmt.allocPrint(a, "module example.com/mono\n\ngo {s}\n\nrequire (\n\texample.com/m1 {s}\n\texample.com/m2 v1.0.0\n\texample.com/m4 v1.0.0\n)\n\nrequire example.com/m3 {s} // indirect\n{s}", .{ s.go, s.m1, s.m3, s.replace }) },
        .{ .path = "go.sum", .contents = try pins(a, mods.items) },
        .{ .path = "apps/a/main.go", .contents = "package main\n\nimport (\n\t\"fmt\"\n\n\t\"example.com/m1/x\"\n\t\"example.com/mono/libs/s\"\n)\n\nfunc main() { fmt.Println(x.X, s.S) }\n" },
        .{ .path = "apps/a/main_test.go", .contents = "package main\n\nimport \"testing\"\n\nfunc TestA(t *testing.T) {}\n" },
        .{ .path = "apps/b/main.go", .contents = "package main\n\nimport \"example.com/m2/y\"\n\nfunc main() { y.Y() }\n" },
        .{ .path = "apps/c/c.go", .contents = "package c\n" },
        .{ .path = "apps/c/c_test.go", .contents = "package c\n\nimport \"example.com/m4\"\n" },
        .{ .path = "libs/s/s.go", .contents = "package s\n\nconst S = \"s\"\n" },
        .{ .path = "testdata/x/go.mod", .contents = "module example.com/ignored\n" },
    });
}

fn withLocal(a: Allocator, files: []Pair) ![]Pair {
    return std.mem.concat(a, Pair, &.{ files, &.{.{ .path = "m1local/go.mod", .contents = "module example.com/m1\n\ngo 1.24\n" }} });
}

fn singleStore(a: Allocator, s: Single, extra: []const Module) ![]const Pair {
    var mods: std.ArrayList(Module) = .empty;
    try mods.appendSlice(a, &.{
        .{ .at = try std.mem.concat(a, u8, &.{ "example.com/m1@", s.m1 }), .packages = &.{.{ .path = "x/x.go", .contents = "package x\n\nconst X = 1\n" }} },
        .{ .at = "example.com/m2@v1.0.0", .requires = &.{"example.com/m3@v1.0.0"}, .packages = &.{
            .{ .path = "y/y.go", .contents = "package y\n\nimport \"example.com/m3/z\"\n\nfunc Y() { z.Z() }\n" },
            .{ .path = "y/y_test.go", .contents = "package y\n\nimport \"example.com/m1/x\"\n" },
            .{ .path = "y/gen.go", .contents = "//go:build ignore\n\npackage main\n\nimport \"example.com/m4\"\n" },
        } },
        .{ .at = try std.mem.concat(a, u8, &.{ "example.com/m3@", s.m3 }), .packages = &.{.{ .path = "z/z.go", .contents = "package z\n\nfunc Z() {}\n" }} },
        .{ .at = "example.com/m4@v1.0.0", .packages = &.{.{ .path = "m4.go", .contents = "package m4\n" }} },
    });
    try mods.appendSlice(a, extra);
    return storeFiles(a, mods.items);
}

test "bumping a directly imported module keeps only its users and the non-Go readers of go.sum, after following the others' imports round by round" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head: Single = .{ .m1 = "v1.1.0" };
    const o = try run(a, try single(a, .{}), try single(a, head), try singleStore(a, head, &.{}), &single_targets);
    try expectTargets(o, &.{ "//:lock-digest", "//apps/a:a", "//apps/a:test" });
    try testing.expect(o.rounds >= 2);
}

test "bumping a module reached only through another module's package keeps exactly the packages that reach it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head: Single = .{ .m3 = "v1.0.1" };
    const o = try run(a, try single(a, .{}), try single(a, head), try singleStore(a, head, &.{}), &single_targets);
    try expectTargets(o, &.{ "//:lock-digest", "//apps/b:b", "//apps/b:vet" });
}

test "a go.sum line no package reaches keeps no Go target, and test-only imports count only for test and vet targets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head: Single = .{ .extra_sum = &.{"example.com/unused@v0.1.0"} };
    const o = try run(a, try single(a, .{}), try single(a, head), try singleStore(a, head, &.{.{ .at = "example.com/unused@v0.1.0" }}), &single_targets);
    try expectTargets(o, &.{"//:lock-digest"});
}

test "a test-only import makes the test target, not the library, affected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base_files = try single(a, .{});
    const head_files = try a.dupe(Pair, base_files);
    for (head_files) |*f| if (std.mem.eql(u8, f.path, "go.sum")) {
        f.contents = try std.mem.replaceOwned(u8, a, f.contents, try h1(a, "example.com/m4@v1.0.0"), try h1(a, "tampered"));
    };
    const o = try run(a, base_files, head_files, try singleStore(a, .{}, &.{}), &single_targets);
    try expectTargets(o, &.{ "//:lock-digest", "//apps/c:test" });
}

test "a local replacement of another version does not hide a bump of the replaced module" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const versioned = "\nreplace example.com/m1 v1.0.0 => ./m1local\n";
    const head: Single = .{ .m1 = "v1.2.0", .replace = versioned };
    const o = try run(a, try withLocal(a, try single(a, .{ .m1 = "v1.1.0", .replace = versioned })), try withLocal(a, try single(a, head)), try singleStore(a, head, &.{}), &single_targets);
    try expectTargets(o, &.{ "//:lock-digest", "//apps/a:a", "//apps/a:test" });
}

test "a go directive change keeps every Go target of the module" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = try run(a, try single(a, .{}), try single(a, .{ .go = "1.25" }), try singleStore(a, .{}, &.{}), &single_targets);
    try expectTargets(o, &.{ "//:lock-digest", "//apps/a:a", "//apps/a:test", "//apps/b:b", "//apps/b:vet", "//apps/c:c", "//apps/c:test", "//libs/s:s" });
}

test "a module missing from the store falls back to global" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head: Single = .{ .m3 = "v1.0.1" };
    const store = try singleStore(a, head, &.{});
    var kept: std.ArrayList(Pair) = .empty;
    for (store) |f| if (std.mem.find(u8, f.path, "m2/@v/v1.0.0.ziphash") == null) try kept.append(a, f);
    try expectGlobal(try run(a, try single(a, .{}), try single(a, head), kept.items, &single_targets), "example.com/m2@v1.0.0 is not in store \"//:go-workspace\"");
}

test "a go.mod missing from the store keeps every target of the workspace" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head: Single = .{ .m1 = "v1.1.0" };
    const store = try singleStore(a, head, &.{});
    var kept: std.ArrayList(Pair) = .empty;
    for (store) |f| if (std.mem.find(u8, f.path, "m4/@v/v1.0.0.mod") == null) try kept.append(a, f);
    const o = try run(a, try single(a, .{}), try single(a, head), kept.items, &single_targets);
    try expectTargets(o, &.{ "//:lock-digest", "//apps/a:a", "//apps/a:test", "//apps/b:b", "//apps/b:vet", "//apps/c:c", "//apps/c:test", "//libs/s:s" });
}

test "a file excluded only by a platform constraint still counts, a //go:build ignore file does not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base_files = try single(a, .{});
    const head_files = try single(a, .{ .extra_sum = &.{"example.com/m5@v1.0.0"} });
    for (head_files) |*f| if (std.mem.eql(u8, f.path, "go.mod")) {
        f.contents = try std.mem.concat(a, u8, &.{ f.contents, "\nrequire example.com/m5 v1.0.0 // indirect\n" });
    };
    const store = try singleStore(a, .{}, &.{
        .{ .at = "example.com/m5@v1.0.0", .packages = &.{.{ .path = "m5.go", .contents = "package m5\n" }} },
    });
    var patched: std.ArrayList(Pair) = .empty;
    for (store) |f| {
        if (std.mem.endsWith(u8, f.path, "m1@v1.0.0/x/x.go")) {
            try patched.append(a, f);
            try patched.append(a, .{ .path = "example.com/m1@v1.0.0/x/x_windows.go", .contents = "//go:build windows\n\npackage x\n\nimport \"example.com/m5\"\n" });
            continue;
        }
        if (std.mem.endsWith(u8, f.path, "m3@v1.0.0/z/z.go")) {
            try patched.append(a, f);
            try patched.append(a, .{ .path = "example.com/m3@v1.0.0/z/gen.go", .contents = "//go:build ignore\n\npackage main\n\nimport \"example.com/m5\"\n" });
            continue;
        }
        try patched.append(a, f);
    }
    const o = try run(a, base_files, head_files, patched.items, &single_targets);
    try expectTargets(o, &.{ "//:lock-digest", "//apps/a:a", "//apps/a:test" });
}

const work_reads = &[_][]const u8{ "go.work", "q/go.mod", "q/go.sum", "i/go.mod", "i/go.sum", "sh/go.mod" };

const work_targets = [_]affected.Candidate{
    .{ .label = "//:go-workspace", .package = "", .rule = "go_workspace", .reads = work_reads },
    .{ .label = "//i:i", .package = "i", .rule = "go_library", .reads = work_reads },
    .{ .label = "//q:q", .package = "q", .rule = "go_binary", .reads = work_reads },
    .{ .label = "//sh:sh", .package = "sh", .rule = "go_library", .reads = work_reads },
};

const Work = struct {
    m4: []const u8 = "v1.0.0",
    i_imports_m6: bool = false,
    old_mod: bool = false,
    sh_module: []const u8 = "example.com/sh",
};

fn work(a: Allocator, w: Work) ![]Pair {
    const m4 = try std.mem.concat(a, u8, &.{ "example.com/m4@", w.m4 });
    return a.dupe(Pair, &.{
        .{ .path = "go.work", .contents = "go 1.24\n\nuse (\n\t./i\n\t./q\n\t./sh\n)\n" },
        .{ .path = "q/go.mod", .contents = try std.fmt.allocPrint(a, "module example.com/q\n\ngo 1.24\n\nrequire example.com/m4 {s}\n", .{w.m4}) },
        .{ .path = "q/go.sum", .contents = try std.mem.concat(a, u8, &.{ try pins(a, &.{ m4, "example.com/m6@v1.1.0" }), if (w.old_mod) try std.fmt.allocPrint(a, "example.com/m4 v1.0.0/go.mod {s}\n", .{try h1(a, "example.com/m4@v1.0.0/go.mod")}) else "" }) },
        .{ .path = "q/main.go", .contents = "package main\n\nimport (\n\t\"example.com/m4/z\"\n\t\"example.com/sh\"\n)\n\nfunc main() { z.Z(sh.Sh) }\n" },
        .{ .path = "i/go.mod", .contents = "module example.com/i\n\ngo 1.24\n\nrequire example.com/m5 v1.0.0\n" },
        .{ .path = "i/go.sum", .contents = try pins(a, &.{"example.com/m5@v1.0.0"}) },
        .{ .path = "i/i.go", .contents = if (w.i_imports_m6) "package i\n\nimport (\n\t\"example.com/m5\"\n\t\"example.com/m6\"\n)\n" else "package i\n\nimport (\n\t\"example.com/m5\"\n\t\"example.com/sh\"\n)\n" },
        .{ .path = "sh/go.mod", .contents = try std.fmt.allocPrint(a, "module {s}\n\ngo 1.24\n", .{w.sh_module}) },
        .{ .path = "sh/sh.go", .contents = "package sh\n\nconst Sh = \"sh\"\n" },
    });
}

const M4 = struct {
    version: []const u8,
    requires: []const []const u8 = &.{},
};

fn workStore(a: Allocator, m4s: []const M4) ![]const Pair {
    var mods: std.ArrayList(Module) = .empty;
    for (m4s) |m| try mods.append(a, .{ .at = try std.mem.concat(a, u8, &.{ "example.com/m4@", m.version }), .requires = m.requires, .packages = &.{.{ .path = "z/z.go", .contents = "package z\n\nfunc Z(string) {}\n" }} });
    try mods.appendSlice(a, &.{
        .{ .at = "example.com/m5@v1.0.0", .packages = &.{.{ .path = "m5.go", .contents = "package m5\n" }} },
        .{ .at = "example.com/m6@v1.1.0", .packages = &.{.{ .path = "m6.go", .contents = "package m6\n" }} },
    });
    return storeFiles(a, mods.items);
}

test "go.work: a bump in one module keeps only the packages that import the bumped module" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = try run(a, try work(a, .{}), try work(a, .{ .m4 = "v1.1.0" }), try workStore(a, &.{.{ .version = "v1.1.0" }}), &work_targets);
    try expectTargets(o, &.{"//q:q"});
}

test "go.work: a package reaching a module whose selection can move with the bumped module's requirements is kept" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base_files = try work(a, .{ .i_imports_m6 = true });
    const head_files = try work(a, .{ .m4 = "v1.1.0", .i_imports_m6 = true, .old_mod = true });
    const raised = try run(a, base_files, head_files, try workStore(a, &.{ .{ .version = "v1.0.0" }, .{ .version = "v1.1.0", .requires = &.{"example.com/m6@v1.1.0"} } }), &work_targets);
    try expectTargets(raised, &.{ "//i:i", "//q:q" });
    const dropped = try run(a, base_files, head_files, try workStore(a, &.{ .{ .version = "v1.0.0", .requires = &.{"example.com/m6@v1.1.0"} }, .{ .version = "v1.1.0" } }), &work_targets);
    try expectTargets(dropped, &.{ "//i:i", "//q:q" });
    const untouched = try run(a, base_files, head_files, try workStore(a, &.{ .{ .version = "v1.0.0" }, .{ .version = "v1.1.0" } }), &work_targets);
    try expectTargets(untouched, &.{"//q:q"});
}

test "go.work: when the old version's go.mod is not in the store, unrequired modules are kept and required ones are not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const store = try workStore(a, &.{.{ .version = "v1.1.0" }});
    const unknown_m6 = try run(a, try work(a, .{ .i_imports_m6 = true }), try work(a, .{ .m4 = "v1.1.0", .i_imports_m6 = true, .old_mod = true }), store, &work_targets);
    try expectTargets(unknown_m6, &.{ "//i:i", "//q:q" });
    const rooted = try run(a, try work(a, .{}), try work(a, .{ .m4 = "v1.1.0" }), store, &work_targets);
    try expectTargets(rooted, &.{"//q:q"});
}

test "go.work: renaming a workspace module keeps every Go target of the workspace" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = try run(a, try work(a, .{}), try work(a, .{ .sh_module = "example.com/shared" }), try workStore(a, &.{.{ .version = "v1.0.0" }}), &work_targets);
    try expectTargets(o, &.{ "//i:i", "//q:q", "//sh:sh" });
}

test "editing go.work keeps every Go target of the workspace" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = try work(a, .{});
    for (head) |*f| if (std.mem.eql(u8, f.path, "go.work")) {
        f.contents = try std.mem.concat(a, u8, &.{ f.contents, "\ntoolchain go1.24.1\n" });
    };
    const o = try run(a, try work(a, .{}), head, try workStore(a, &.{.{ .version = "v1.0.0" }}), &work_targets);
    try expectTargets(o, &.{ "//i:i", "//q:q", "//sh:sh" });
}

test "the files request asks for Go sources and lock files, and a request of another protocol is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "{\"protocol\":3,\"files\":[\"**/*.go\",\"**/go.mod\",\"**/go.sum\",\"**/go.work\",\"**/go.work.sum\"]}",
        try affected.respond(a, "{\"protocol\":3,\"request\":\"files\",\"changed\":[]}"),
    );
    try testing.expectEqualStrings(
        "{\"protocol\":3,\"error\":\"unsupported affected protocol\"}",
        try affected.respond(a, "{\"protocol\":2,\"request\":\"files\"}"),
    );
}
