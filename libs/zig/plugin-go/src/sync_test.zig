const std = @import("std");
const testing = std.testing;
const sdk = @import("sindri_plugin");
const root = @import("root.zig");
const sync = @import("sync.zig");

const File = sync.File;
const zero_hash = "h1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";

fn list(a: std.mem.Allocator, line: *std.ArrayList(u8), label: []const u8, items: []const []const u8) !void {
    if (items.len == 0) return;
    try line.print(a, " {s}=", .{label});
    for (items, 0..) |item, i| try line.print(a, "{s}{s}", .{ if (i > 0) "," else "", item });
}

fn summary(a: std.mem.Allocator, targets: []const sync.Target) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (targets) |t| {
        var line: std.ArrayList(u8) = .empty;
        try line.print(a, "{s}:{s} {s}", .{ t.dir, t.name, t.rule });
        try list(a, &line, "srcs", t.srcs);
        try list(a, &line, "globs", t.globs);
        if (t.files) |files| {
            if (!std.mem.eql(u8, std.mem.join(a, ",", files) catch unreachable, std.mem.join(a, ",", t.srcs) catch unreachable)) try list(a, &line, "files", files);
        } else try line.appendSlice(a, " nofiles");
        try list(a, &line, "provides", t.provides);
        var deps: std.ArrayList([]const u8) = .empty;
        for (t.deps) |d| try deps.append(a, switch (d) {
            .import => |key| key,
            .target => |x| try std.fmt.allocPrint(a, "//{s}:{s}", .{ x.dir, x.name }),
        });
        try list(a, &line, "deps", deps.items);
        for (t.attrs) |attr| try line.print(a, " {s}={s}", .{ attr.key, attr.value });
        try out.append(a, line.items);
    }
    return out.items;
}

fn run(a: std.mem.Allocator, files: []const File, message: *[]const u8) ![]const sync.Target {
    return sync.resolve(a, files, null, .{}, message);
}

fn expectSummary(files: []const File, expected: []const []const u8) !void {
    try expectSkippedSummary(files, &.{}, expected);
}

fn expectSkippedSummary(files: []const File, skip: []const sdk.sync.Skip, expected: []const []const u8) !void {
    try expectListedSummary(files, null, skip, expected);
}

fn expectListedSummary(files: []const File, paths: ?[]const []const u8, skip: []const sdk.sync.Skip, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var message: []const u8 = "";
    const targets = sync.resolve(a, files, paths, .{ .list = skip }, &message) catch |err| {
        std.debug.print("{s}\n", .{message});
        return err;
    };
    try testing.expectEqualDeep(expected, try summary(a, targets));
}

fn expectFailure(files: []const File, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var message: []const u8 = "";
    try testing.expectError(error.InvalidInput, run(arena.allocator(), files, &message));
    try testing.expectEqualStrings(expected, message);
}

const single = [_]File{
    .{ .path = "go.mod", .contents = "module example.com/mono\n\ngo 1.23\n\nrequire rsc.io/quote/v3 v3.1.0\n" },
    .{ .path = "go.sum", .contents = "rsc.io/quote/v3 v3.1.0 " ++ zero_hash ++ "\n" },
    .{ .path = "apps/a/main.go", .contents = "package main\n\nimport (\n\t\"fmt\"\n\t\"example.com/mono/libs/greet\"\n)\n" },
    .{ .path = "apps/a/main_test.go", .contents = "package main\n\nimport \"testing\"\n" },
    .{ .path = "apps/b/main.go", .contents = "package main\n\nimport (\n\t\"example.com/mono/libs/greet\"\n\t\"rsc.io/quote/v3\"\n)\n" },
    .{ .path = "libs/greet/greet.go", .contents = "package greet\n" },
    .{ .path = "libs/greet/gen.go", .contents = "//go:build ignore\n\npackage main\n\nimport \"os\"\n" },
    .{ .path = "libs/greet/greet_windows.go", .contents = "//go:build windows\n\npackage greet\n\nimport \"syscall\"\n" },
    .{ .path = "libs/greet/greet_test.go", .contents = "package greet_test\n\nimport \"example.com/mono/libs/greet\"\n" },
    .{ .path = "libs/greet/testdata/broken.go", .contents = "not go" },
    .{ .path = "libs/greet/_scratch.go", .contents = "not go" },
    .{ .path = "vendor/x/y.go", .contents = "not go" },
};

test "one root go.mod with two apps and a shared library" {
    try expectSummary(&single, &.{
        ":go-workspace go_workspace srcs=go.mod,go.sum deps=//:rsc.io_quote_v3",
        ":rsc.io_quote_v3 go_third_party importpath=rsc.io/quote/v3",
        "apps/a:a go_binary srcs=main.go provides=example.com/mono/apps/a deps=//:go-workspace,example.com/mono/libs/greet,fmt",
        "apps/a:test go_test srcs=main.go,main_test.go deps=//:go-workspace,example.com/mono/libs/greet,fmt,testing",
        "apps/a:vet go_vet srcs=main.go,main_test.go deps=//:go-workspace,example.com/mono/libs/greet,fmt,testing",
        "apps/a:fmt go_fmt srcs=main.go,main_test.go",
        "apps/a:fmt-check go_fmt_check srcs=main.go,main_test.go",
        "apps/b:b go_binary srcs=main.go provides=example.com/mono/apps/b deps=//:go-workspace,example.com/mono/libs/greet,//:rsc.io_quote_v3",
        "apps/b:vet go_vet srcs=main.go deps=//:go-workspace,example.com/mono/libs/greet,//:rsc.io_quote_v3",
        "apps/b:fmt go_fmt srcs=main.go",
        "apps/b:fmt-check go_fmt_check srcs=main.go",
        "libs/greet:greet go_library srcs=greet.go,greet_windows.go provides=example.com/mono/libs/greet deps=//:go-workspace,syscall",
        "libs/greet:test go_test srcs=greet.go,greet_test.go,greet_windows.go deps=//:go-workspace,example.com/mono/libs/greet,syscall",
        "libs/greet:vet go_vet srcs=greet.go,greet_test.go,greet_windows.go deps=//:go-workspace,example.com/mono/libs/greet,syscall",
        "libs/greet:fmt go_fmt srcs=greet.go,greet_test.go,greet_windows.go",
        "libs/greet:fmt-check go_fmt_check srcs=greet.go,greet_test.go,greet_windows.go",
    });
}

const work = [_]File{
    .{ .path = "go.work", .contents = "go 1.23\n\nuse (\n\t./app\n\t./greet\n\t./util\n)\n" },
    .{ .path = "go.work.sum", .contents = "golang.org/x/text v0.3.0 " ++ zero_hash ++ "\n" },
    .{ .path = "app/go.mod", .contents = "module example.com/app\n\ngo 1.23\n\nrequire example.com/greet v0.0.0\n\nreplace example.com/greet => ../greet\n" },
    .{ .path = "app/go.sum", .contents = "rsc.io/quote/v3 v3.1.0 " ++ zero_hash ++ "\n" },
    .{ .path = "app/main.go", .contents = "package main\n\nimport (\n\t\"example.com/greet\"\n\t\"rsc.io/quote/v3\"\n)\n" },
    .{ .path = "greet/go.mod", .contents = "module example.com/greet\n\ngo 1.23\n" },
    .{ .path = "greet/greet.go", .contents = "package greet\n\nimport \"example.com/util/strs\"\n" },
    .{ .path = "util/go.mod", .contents = "module example.com/util\n\ngo 1.23\n" },
    .{ .path = "util/strs/strs.go", .contents = "package strs\n" },
};

test "a go.work with three modules: cross-module imports become deps, every module's go.mod is a lock input" {
    try expectSummary(&work, &.{
        ":go-workspace go_workspace srcs=app/go.mod,app/go.sum,go.work,go.work.sum,greet/go.mod,util/go.mod deps=//:rsc.io_quote_v3",
        ":rsc.io_quote_v3 go_third_party importpath=rsc.io/quote/v3",
        "app:app go_binary srcs=main.go provides=example.com/app deps=//:go-workspace,example.com/greet,//:rsc.io_quote_v3",
        "app:vet go_vet srcs=main.go deps=//:go-workspace,example.com/greet,//:rsc.io_quote_v3",
        "app:fmt go_fmt srcs=main.go",
        "app:fmt-check go_fmt_check srcs=main.go",
        "greet:greet go_library srcs=greet.go provides=example.com/greet deps=//:go-workspace,example.com/util/strs",
        "greet:vet go_vet srcs=greet.go deps=//:go-workspace,example.com/util/strs",
        "greet:fmt go_fmt srcs=greet.go",
        "greet:fmt-check go_fmt_check srcs=greet.go",
        "util/strs:strs go_library srcs=strs.go provides=example.com/util/strs deps=//:go-workspace",
        "util/strs:vet go_vet srcs=strs.go deps=//:go-workspace",
        "util/strs:fmt go_fmt srcs=strs.go",
        "util/strs:fmt-check go_fmt_check srcs=strs.go",
    });
}

test "the go_workspace target has no attributes, and a go_third_party target has only its import path" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const files = try std.json.Stringify.valueAlloc(a, work, .{});
    const request = try std.fmt.allocPrint(a, "{{\"protocol\":3,\"request\":\"resolve\",\"files\":{s},\"skip\":[],\"options\":{{}}}}", .{files});
    const out = try root.resolve(a, request);
    try testing.expect(std.mem.startsWith(u8, out, "{\"protocol\":3,\"packages\":[{\"dir\":\"\",\"targets\":[{\"rule\":\"go_workspace\",\"name\":\"go-workspace\",\"srcs\":[\"app/go.mod\",\"app/go.sum\",\"go.work\",\"go.work.sum\",\"greet/go.mod\",\"util/go.mod\"],\"globs\":[],\"files\":[\"app/go.mod\",\"app/go.sum\",\"go.work\",\"go.work.sum\",\"greet/go.mod\",\"util/go.mod\"],\"provides\":[],\"deps\":[{\"dir\":\"\",\"name\":\"rsc.io_quote_v3\"}]},{\"rule\":\"go_third_party\",\"name\":\"rsc.io_quote_v3\",\"srcs\":[],\"globs\":[],\"files\":[],\"provides\":[],\"deps\":[],\"attrs\":{\"importpath\":\"rsc.io/quote/v3\"}}"));
}

test "go.work errors: a use without go.mod, a replace outside the workspace, a malformed go.mod" {
    try expectFailure(&.{
        .{ .path = "go.work", .contents = "go 1.23\nuse ./missing\n" },
    }, "go.work:2: use ./missing: missing/go.mod does not exist");
    try expectFailure(&.{
        .{ .path = "svc/go.mod", .contents = "module example.com/svc\nreplace example.com/x => ../../x\n" },
    }, "svc/go.mod:2: replacement directory ../../x leaves the Go workspace at svc");
    try expectFailure(&.{
        .{ .path = "svc/go.mod", .contents = "module example.com/svc\nrequire (\n" },
    }, "svc/go.mod:2: require block is not closed");
}

test "without a path listing (an older Sindri), embeds become globs and drop files except on fmt targets; reserved names get a suffix; import C is skipped" {
    try expectSummary(&.{
        .{ .path = "go.mod", .contents = "module example.com/m\n" },
        .{ .path = "web/web.go", .contents = "package web\n\nimport (\n\t\"C\"\n\t\"embed\"\n)\n\n//go:embed static all:tmpl\nvar fs embed.FS\n" },
        .{ .path = "test/test.go", .contents = "package test\n" },
    }, &.{
        ":go-workspace go_workspace srcs=go.mod",
        "test:test-lib go_library srcs=test.go provides=example.com/m/test deps=//:go-workspace",
        "test:vet go_vet srcs=test.go deps=//:go-workspace",
        "test:fmt go_fmt srcs=test.go",
        "test:fmt-check go_fmt_check srcs=test.go",
        "web:web go_library srcs=web.go globs=static,static/**,tmpl,tmpl/** nofiles provides=example.com/m/web deps=//:go-workspace,embed",
        "web:vet go_vet srcs=web.go globs=static,static/**,tmpl,tmpl/** nofiles deps=//:go-workspace,embed",
        "web:fmt go_fmt srcs=web.go",
        "web:fmt-check go_fmt_check srcs=web.go",
    });
}

const embedding = [_]File{
    .{ .path = "go.mod", .contents = "module example.com/m\n" },
    .{ .path = "web/web.go", .contents = "package web\n\nimport \"embed\"\n\n//go:embed version.json static all:tmpl *.txt gone.json\nvar fs embed.FS\n" },
    .{ .path = "web/web_test.go", .contents = "package web\n\nimport _ \"embed\"\n\n//go:embed testdata/f[a-z].json\nvar fixture []byte\n" },
    .{ .path = "web/mod/go.mod", .contents = "module example.com/m/web/mod\n" },
};

const embedding_paths = [_][]const u8{
    "go.mod",               "other/version.json", "web/BUILD.kdl",      "web/a.txt",
    "web/b.txt",            "web/mod/go.mod",     "web/mod/static.txt", "web/static/.keep",
    "web/static/_x/y",      "web/static/app.css", "web/static/js/a.js", "web/testdata/fa.json",
    "web/testdata/f1.json", "web/tmpl/.hidden",   "web/tmpl/page.html", "web/version.json",
    "web/web.go",           "web/web_test.go",
};

test "with a path listing, embeds resolve to the files Go embeds, so every target keeps its files" {
    try expectListedSummary(&embedding, &embedding_paths, &.{}, &.{
        ":go-workspace go_workspace srcs=go.mod",
        "web:web go_library srcs=version.json,web.go globs=*.txt,static/**,tmpl/** files=a.txt,b.txt,static/app.css,static/js/a.js,tmpl/.hidden,tmpl/page.html,version.json,web.go provides=example.com/m/web deps=//:go-workspace,embed",
        "web:test go_test srcs=testdata/fa.json,version.json,web.go,web_test.go globs=*.txt,static/**,tmpl/** files=a.txt,b.txt,static/app.css,static/js/a.js,testdata/fa.json,tmpl/.hidden,tmpl/page.html,version.json,web.go,web_test.go deps=//:go-workspace,embed",
        "web:vet go_vet srcs=testdata/fa.json,version.json,web.go,web_test.go globs=*.txt,static/**,tmpl/** files=a.txt,b.txt,static/app.css,static/js/a.js,testdata/fa.json,tmpl/.hidden,tmpl/page.html,version.json,web.go,web_test.go deps=//:go-workspace,embed",
        "web:fmt go_fmt srcs=web.go,web_test.go",
        "web:fmt-check go_fmt_check srcs=web.go,web_test.go",
        "web/mod:go-workspace go_workspace srcs=go.mod",
    });
}

const with_native = [_]File{
    .{ .path = "go.mod", .contents = "module example.com/m\n" },
    .{ .path = "cmd/tool/main.go", .contents = "package main\n\nimport (\n\t_ \"embed\"\n\t\"example.com/m/lib\"\n)\n\n//go:embed version.json\nvar v []byte\n" },
    .{ .path = "cmd/tool/extra.go", .contents = "package main\n" },
    .{ .path = "cmd/tool/main_test.go", .contents = "package main\n\nimport \"testing\"\n" },
    .{ .path = "cmd/tool/BUILD.kdl", .contents =
    \\go_binary "tool" { srcs "main.go" }
    \\go_binary "native" {
    \\    srcs "main.go" "version.json"
    \\    goos "linux"
    \\}
    \\go_test "integration" { srcs "main_test.go" }
    \\go_fmt_check "lint"
    \\genrule "gen" { outs "x" }
    \\
    },
    .{ .path = "lib/lib.go", .contents = "package lib\n" },
    .{ .path = "lib/BUILD.kdl", .contents = "go_binary \"stray\"\ngo_library \"lib\"\n" },
    .{ .path = "tests/only_test.go", .contents = "package tests\n" },
    .{ .path = "tests/BUILD.kdl", .contents = "go_library \"tests\"\ngo_vet \"vet2\"\n" },
};

const native_paths = [_][]const u8{ "cmd/tool/BUILD.kdl", "cmd/tool/extra.go", "cmd/tool/main.go", "cmd/tool/main_test.go", "cmd/tool/version.json", "go.mod", "lib/lib.go", "tests/only_test.go" };

test "every other Go target a package's BUILD.kdl has is maintained like the target of its rule" {
    try expectListedSummary(&with_native, &native_paths, &.{}, &.{
        ":go-workspace go_workspace srcs=go.mod",
        "cmd/tool:tool go_binary srcs=extra.go,main.go,version.json provides=example.com/m/cmd/tool deps=//:go-workspace,embed,example.com/m/lib",
        "cmd/tool:test go_test srcs=extra.go,main.go,main_test.go,version.json deps=//:go-workspace,embed,example.com/m/lib,testing",
        "cmd/tool:vet go_vet srcs=extra.go,main.go,main_test.go,version.json deps=//:go-workspace,embed,example.com/m/lib,testing",
        "cmd/tool:fmt go_fmt srcs=extra.go,main.go,main_test.go",
        "cmd/tool:fmt-check go_fmt_check srcs=extra.go,main.go,main_test.go",
        "cmd/tool:native go_binary srcs=extra.go,main.go,version.json deps=//:go-workspace,embed,example.com/m/lib",
        "cmd/tool:integration go_test srcs=extra.go,main.go,main_test.go,version.json deps=//:go-workspace,embed,example.com/m/lib,testing",
        "cmd/tool:lint go_fmt_check srcs=extra.go,main.go,main_test.go",
        "lib:lib go_library srcs=lib.go provides=example.com/m/lib deps=//:go-workspace",
        "lib:vet go_vet srcs=lib.go deps=//:go-workspace",
        "lib:fmt go_fmt srcs=lib.go",
        "lib:fmt-check go_fmt_check srcs=lib.go",
        "lib:stray go_binary srcs=lib.go deps=//:go-workspace",
        "tests:test go_test srcs=only_test.go deps=//:go-workspace",
        "tests:vet go_vet srcs=only_test.go deps=//:go-workspace",
        "tests:fmt go_fmt srcs=only_test.go",
        "tests:fmt-check go_fmt_check srcs=only_test.go",
        "tests:vet2 go_vet srcs=only_test.go deps=//:go-workspace",
    });
}

test "a skipped rule drops its other targets too" {
    try expectListedSummary(&with_native, &native_paths, &.{ .{ .rule = "go_binary", .in = &.{"**"} }, .{ .rule = "go_test", .in = &.{"**"} }, .{ .rule = "go_vet", .in = &.{"**"} }, .{ .rule = "go_fmt", .in = &.{"**"} }, .{ .rule = "go_fmt_check", .in = &.{"**"} } }, &.{
        ":go-workspace go_workspace srcs=go.mod",
        "lib:lib go_library srcs=lib.go provides=example.com/m/lib deps=//:go-workspace",
    });
}

test "a package's BUILD.kdl that is not KDL fails naming it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var message: []const u8 = "";
    try testing.expectError(error.InvalidInput, sync.resolve(arena.allocator(), &.{
        .{ .path = "go.mod", .contents = "module example.com/m\n" },
        .{ .path = "a/a.go", .contents = "package a\n" },
        .{ .path = "a/BUILD.kdl", .contents = "go_library \"a\" {" },
        .{ .path = "b/BUILD.kdl", .contents = "not { kdl" },
    }, null, .{}, &message));
    try testing.expectEqualStrings("a/BUILD.kdl: not valid KDL", message);
}

test "Go's path.Match: stars, single characters, classes and escapes within one name" {
    const m = root.embed.matchName;
    try testing.expect(m("*.txt", "a.txt"));
    try testing.expect(m("*.txt", ".txt"));
    try testing.expect(!m("*.txt", "a.txt.bak"));
    try testing.expect(m("a?c", "abc"));
    try testing.expect(m("a?c", "a\u{e9}c"));
    try testing.expect(!m("a?c", "ac"));
    try testing.expect(m("f[a-c].json", "fb.json"));
    try testing.expect(!m("f[a-c].json", "fd.json"));
    try testing.expect(m("f[^a-c].json", "fd.json"));
    try testing.expect(m("f[xa-cz]", "fz"));
    try testing.expect(m("a\\*b", "a*b"));
    try testing.expect(!m("a\\*b", "axb"));
    try testing.expect(!m("[a-", "a"));
}

test "a local replace target without go.mod fails naming the file and line" {
    try expectFailure(&.{
        .{ .path = "svc/go.mod", .contents = "module example.com/svc\n\nreplace example.com/lib => ./local\n" },
    }, "svc/go.mod:3: replacement directory ./local: svc/local/go.mod does not exist");
}

test "a local replace target stays its own root, and its go.mod is a lock input of the root that replaces with it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var message: []const u8 = "";
    const targets = try run(a, &.{
        .{ .path = "svc/go.mod", .contents = "module example.com/svc\n\nrequire example.com/lib v0.0.0\n\nreplace example.com/lib => ./lib\n" },
        .{ .path = "svc/main.go", .contents = "package main\n\nimport \"example.com/lib/sub\"\n" },
        .{ .path = "svc/lib/go.mod", .contents = "module example.com/lib\n" },
        .{ .path = "svc/lib/lib.go", .contents = "package lib\n" },
        .{ .path = "svc/lib/sub/sub.go", .contents = "package sub\n" },
    }, &message);
    var lines: std.ArrayList([]const u8) = .empty;
    for (try summary(a, targets)) |line| {
        if (std.mem.find(u8, line, " go_workspace ") != null) try lines.append(a, line);
    }
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        "svc:go-workspace go_workspace srcs=go.mod,lib/go.mod",
        "svc/lib:go-workspace go_workspace srcs=go.mod",
    }), lines.items);
    for (targets) |t| {
        if (std.mem.eql(u8, t.dir, "svc/lib/sub") and std.mem.eql(u8, t.name, "sub")) {
            try testing.expectEqualStrings("svc/lib", t.deps[0].target.dir);
        }
    }
}

test "the declare request lists the file globs and every rule sync can emit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        "{\"protocol\":3,\"files\":[\"**/*.go\",\"**/go.mod\",\"**/go.sum\",\"**/go.work\",\"**/go.work.sum\",\"**/BUILD.kdl\"],\"paths\":[\"**\"],\"rules\":[" ++
            "{\"rule\":\"go_workspace\",\"kind\":\"required\",\"name\":\"go-workspace\",\"when\":\"every go.work, and every go.mod outside one; every Go target depends on it\"}," ++
            "{\"rule\":\"go_third_party\",\"kind\":\"required\",\"when\":\"every third-party package a Go workspace's packages import, in the workspace root, named after its import path\"}," ++
            "{\"rule\":\"go_library\",\"kind\":\"required\",\"when\":\"every Go package other than main, named after its import path, and every other go_library its BUILD.kdl has\"}," ++
            "{\"rule\":\"go_binary\",\"kind\":\"default\",\"when\":\"every main package, named after its import path, and every other go_binary its BUILD.kdl has\"}," ++
            "{\"rule\":\"go_test\",\"kind\":\"default\",\"name\":\"test\",\"when\":\"every package with _test.go files, and every other go_test its BUILD.kdl has\"}," ++
            "{\"rule\":\"go_vet\",\"kind\":\"default\",\"name\":\"vet\",\"when\":\"every package, and every other go_vet its BUILD.kdl has\"}," ++
            "{\"rule\":\"go_fmt\",\"kind\":\"default\",\"name\":\"fmt\",\"when\":\"every package, and every other go_fmt its BUILD.kdl has\"}," ++
            "{\"rule\":\"go_fmt_check\",\"kind\":\"default\",\"name\":\"fmt-check\",\"when\":\"every package, and every other go_fmt_check its BUILD.kdl has\"}" ++
            "],\"options\":[]}",
        try root.resolve(arena.allocator(), "{\"protocol\":3,\"request\":\"declare\"}"),
    );
}

test "a request of sync protocol 1, the old files request, an unknown request and malformed JSON are refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("{\"protocol\":3,\"error\":\"unsupported sync protocol 1\"}", try root.resolve(a, "{\"protocol\":1,\"request\":\"files\"}"));
    try testing.expectEqualStrings("{\"protocol\":3,\"error\":\"unknown request\"}", try root.resolve(a, "{\"protocol\":3,\"request\":\"files\"}"));
    try testing.expectEqualStrings("{\"protocol\":3,\"error\":\"malformed resolve request\"}", try root.resolve(a, "{"));
}

test "a rule skipped in the whole scope is never emitted" {
    try expectSkippedSummary(&work, &.{
        .{ .rule = "go_vet", .in = &.{"**"} },
        .{ .rule = "go_fmt_check", .in = &.{"**"} },
    }, &.{
        ":go-workspace go_workspace srcs=app/go.mod,app/go.sum,go.work,go.work.sum,greet/go.mod,util/go.mod deps=//:rsc.io_quote_v3",
        ":rsc.io_quote_v3 go_third_party importpath=rsc.io/quote/v3",
        "app:app go_binary srcs=main.go provides=example.com/app deps=//:go-workspace,example.com/greet,//:rsc.io_quote_v3",
        "app:fmt go_fmt srcs=main.go",
        "greet:greet go_library srcs=greet.go provides=example.com/greet deps=//:go-workspace,example.com/util/strs",
        "greet:fmt go_fmt srcs=greet.go",
        "util/strs:strs go_library srcs=strs.go provides=example.com/util/strs deps=//:go-workspace",
        "util/strs:fmt go_fmt srcs=strs.go",
    });
}

test "a rule skipped in a directory glob is dropped there and kept elsewhere" {
    try expectSkippedSummary(&single, &.{
        .{ .rule = "go_test", .in = &.{"libs/**"} },
        .{ .rule = "go_binary", .in = &.{"apps/b"} },
        .{ .rule = "go_fmt", .in = &.{ "apps/**", "libs/greet" } },
        .{ .rule = "go_fmt_check", .in = &.{"apps/**"} },
    }, &.{
        ":go-workspace go_workspace srcs=go.mod,go.sum deps=//:rsc.io_quote_v3",
        ":rsc.io_quote_v3 go_third_party importpath=rsc.io/quote/v3",
        "apps/a:a go_binary srcs=main.go provides=example.com/mono/apps/a deps=//:go-workspace,example.com/mono/libs/greet,fmt",
        "apps/a:test go_test srcs=main.go,main_test.go deps=//:go-workspace,example.com/mono/libs/greet,fmt,testing",
        "apps/a:vet go_vet srcs=main.go,main_test.go deps=//:go-workspace,example.com/mono/libs/greet,fmt,testing",
        "apps/b:vet go_vet srcs=main.go deps=//:go-workspace,example.com/mono/libs/greet,//:rsc.io_quote_v3",
        "libs/greet:greet go_library srcs=greet.go,greet_windows.go provides=example.com/mono/libs/greet deps=//:go-workspace,syscall",
        "libs/greet:vet go_vet srcs=greet.go,greet_test.go,greet_windows.go deps=//:go-workspace,example.com/mono/libs/greet,syscall",
        "libs/greet:fmt-check go_fmt_check srcs=greet.go,greet_test.go,greet_windows.go",
    });
}

test "the resolve request's skip list reaches the reply" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try root.resolve(a,
        \\{"protocol":3,"request":"resolve","options":{},
        \\"skip":[{"rule":"go_vet","in":["**"]},{"rule":"go_fmt","in":["**"]},{"rule":"go_fmt_check","in":["lib"]}],
        \\"files":[{"path":"go.mod","contents":"module example.com/m\n"},{"path":"lib/lib.go","contents":"package lib\n"}]}
    );
    try testing.expectEqualStrings(
        \\{"protocol":3,"packages":[{"dir":"","targets":[{"rule":"go_workspace","name":"go-workspace","srcs":["go.mod"],"globs":[],"files":["go.mod"],"provides":[],"deps":[]}]},{"dir":"lib","targets":[{"rule":"go_library","name":"lib","srcs":["lib.go"],"globs":[],"files":["lib.go"],"provides":["example.com/m/lib"],"deps":[{"dir":"","name":"go-workspace"}]}]}]}
    , out);
}

test "no target keeps a dep on a target the skip set drops" {
    try expectSkippedSummary(&.{
        .{ .path = "go.mod", .contents = "module example.com/m\n" },
        .{ .path = "lib/lib.go", .contents = "package lib\n" },
    }, &.{
        .{ .rule = "go_workspace", .in = &.{"**"} },
        .{ .rule = "go_fmt", .in = &.{"**"} },
        .{ .rule = "go_fmt_check", .in = &.{"**"} },
    }, &.{
        "lib:lib go_library srcs=lib.go provides=example.com/m/lib",
        "lib:vet go_vet srcs=lib.go",
    });
}

test "third-party imports become go_third_party targets in the root, named after the import path with a suffix on a clash" {
    try expectSummary(&.{
        .{ .path = "go.mod", .contents = "module example.com/rsc.io_x\n" },
        .{ .path = "x.go", .contents = "package x\n" },
        .{ .path = "lib/lib.go", .contents = "package lib\n\nimport (\n\t\"C\"\n\t\"fmt\"\n\t\"github.com/google/uuid\"\n\t\"example.com/rsc.io_x/sub\"\n\t\"example.com/rsc.io_xyz\"\n\t\"example.com/other/pkg\"\n)\n" },
        .{ .path = "lib/lib_test.go", .contents = "package lib\n\nimport (\n\t\"testing\"\n\t\"rsc.io/x\"\n\t\"rsc.io_x\"\n)\n" },
        .{ .path = "sub/sub.go", .contents = "package sub\n" },
        .{ .path = "other/go.mod", .contents = "module example.com/other\n" },
        .{ .path = "other/pkg/pkg.go", .contents = "package pkg\n\nimport \"github.com/google/uuid\"\n" },
    }, &.{
        ":rsc.io_x go_library srcs=x.go provides=example.com/rsc.io_x deps=//:go-workspace",
        ":vet go_vet srcs=x.go deps=//:go-workspace",
        ":fmt go_fmt srcs=x.go",
        ":fmt-check go_fmt_check srcs=x.go",
        ":go-workspace go_workspace srcs=go.mod deps=//:example.com_rsc.io_xyz,//:github.com_google_uuid,//:rsc.io_x-2,//:rsc.io_x-3",
        ":example.com_rsc.io_xyz go_third_party importpath=example.com/rsc.io_xyz",
        ":github.com_google_uuid go_third_party importpath=github.com/google/uuid",
        ":rsc.io_x-2 go_third_party importpath=rsc.io/x",
        ":rsc.io_x-3 go_third_party importpath=rsc.io_x",
        "lib:lib go_library srcs=lib.go provides=example.com/rsc.io_x/lib deps=//:go-workspace,example.com/other/pkg,example.com/rsc.io_x/sub,//:example.com_rsc.io_xyz,fmt,//:github.com_google_uuid",
        "lib:test go_test srcs=lib.go,lib_test.go deps=//:go-workspace,example.com/other/pkg,example.com/rsc.io_x/sub,//:example.com_rsc.io_xyz,fmt,//:github.com_google_uuid,//:rsc.io_x-2,//:rsc.io_x-3,testing",
        "lib:vet go_vet srcs=lib.go,lib_test.go deps=//:go-workspace,example.com/other/pkg,example.com/rsc.io_x/sub,//:example.com_rsc.io_xyz,fmt,//:github.com_google_uuid,//:rsc.io_x-2,//:rsc.io_x-3,testing",
        "lib:fmt go_fmt srcs=lib.go,lib_test.go",
        "lib:fmt-check go_fmt_check srcs=lib.go,lib_test.go",
        "other:go-workspace go_workspace srcs=go.mod deps=//other:github.com_google_uuid",
        "other:github.com_google_uuid go_third_party importpath=github.com/google/uuid",
        "other/pkg:pkg go_library srcs=pkg.go provides=example.com/other/pkg deps=//other:go-workspace,//other:github.com_google_uuid",
        "other/pkg:vet go_vet srcs=pkg.go deps=//other:go-workspace,//other:github.com_google_uuid",
        "other/pkg:fmt go_fmt srcs=pkg.go",
        "other/pkg:fmt-check go_fmt_check srcs=pkg.go",
        "sub:sub go_library srcs=sub.go provides=example.com/rsc.io_x/sub deps=//:go-workspace",
        "sub:vet go_vet srcs=sub.go deps=//:go-workspace",
        "sub:fmt go_fmt srcs=sub.go",
        "sub:fmt-check go_fmt_check srcs=sub.go",
    });
}

test "a go.work module importing another module of the workspace gets no go_third_party target for it" {
    try expectSummary(&.{
        .{ .path = "go.work", .contents = "go 1.23\n\nuse (\n\t./a\n\t./b\n)\n" },
        .{ .path = "a/go.mod", .contents = "module example.com/a\n" },
        .{ .path = "a/a.go", .contents = "package a\n\nimport \"github.com/google/uuid\"\n" },
        .{ .path = "b/go.mod", .contents = "module example.com/b\n" },
        .{ .path = "b/main.go", .contents = "package main\n\nimport (\n\t\"example.com/a\"\n\t\"example.com/a/missing\"\n\t\"rsc.io/quote/v3\"\n)\n" },
    }, &.{
        ":go-workspace go_workspace srcs=a/go.mod,b/go.mod,go.work deps=//:github.com_google_uuid,//:rsc.io_quote_v3",
        ":github.com_google_uuid go_third_party importpath=github.com/google/uuid",
        ":rsc.io_quote_v3 go_third_party importpath=rsc.io/quote/v3",
        "a:a go_library srcs=a.go provides=example.com/a deps=//:go-workspace,//:github.com_google_uuid",
        "a:vet go_vet srcs=a.go deps=//:go-workspace,//:github.com_google_uuid",
        "a:fmt go_fmt srcs=a.go",
        "a:fmt-check go_fmt_check srcs=a.go",
        "b:b go_binary srcs=main.go provides=example.com/b deps=//:go-workspace,example.com/a,example.com/a/missing,//:rsc.io_quote_v3",
        "b:vet go_vet srcs=main.go deps=//:go-workspace,example.com/a,example.com/a/missing,//:rsc.io_quote_v3",
        "b:fmt go_fmt srcs=main.go",
        "b:fmt-check go_fmt_check srcs=main.go",
    });
}
