const std = @import("std");
const testing = std.testing;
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

fn run(a: std.mem.Allocator, files: []const File, stores: []const sync.Store, message: *[]const u8) ![]const sync.Target {
    return sync.resolve(a, files, stores, message);
}

fn expectSummary(files: []const File, stores: []const sync.Store, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var message: []const u8 = "";
    const targets = run(a, files, stores, &message) catch |err| {
        std.debug.print("{s}\n", .{message});
        return err;
    };
    try testing.expectEqualDeep(expected, try summary(a, targets));
}

fn expectFailure(files: []const File, stores: []const sync.Store, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var message: []const u8 = "";
    try testing.expectError(error.InvalidInput, run(arena.allocator(), files, stores, &message));
    try testing.expectEqualStrings(expected, message);
}

const single = [_]File{
    .{ .path = "go.mod", .contents = "module example.com/mono\n\ngo 1.23\n\nrequire rsc.io/quote/v3 v3.1.0\n" },
    .{ .path = "go.sum", .contents = "rsc.io/quote/v3 v3.1.0 " ++ zero_hash ++ "\n" },
    .{ .path = "sindri-go-deps.json", .contents = "{}" },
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
    try expectSummary(&single, &.{}, &.{
        ":go-workspace go_workspace srcs=go.mod,go.sum",
        ":go-deps go_deps globs=apps/a/*.go,apps/b/*.go,libs/greet/*.go files=apps/a/main.go,apps/a/main_test.go,apps/b/main.go,libs/greet/greet.go,libs/greet/greet_test.go,libs/greet/greet_windows.go deps=//:go-workspace",
        ":go-deps-check go_deps_check srcs=sindri-go-deps.json globs=apps/a/*.go,apps/b/*.go,libs/greet/*.go files=apps/a/main.go,apps/a/main_test.go,apps/b/main.go,libs/greet/greet.go,libs/greet/greet_test.go,libs/greet/greet_windows.go,sindri-go-deps.json deps=//:go-workspace",
        "apps/a:a go_binary srcs=main.go provides=example.com/mono/apps/a deps=//:go-workspace,example.com/mono/libs/greet,fmt",
        "apps/a:test go_test srcs=main.go,main_test.go deps=//:go-workspace,example.com/mono/libs/greet,fmt,testing",
        "apps/a:vet go_vet srcs=main.go,main_test.go deps=//:go-workspace,example.com/mono/libs/greet,fmt,testing",
        "apps/a:fmt go_fmt srcs=main.go,main_test.go",
        "apps/a:fmt-check go_fmt_check srcs=main.go,main_test.go",
        "apps/b:b go_binary srcs=main.go provides=example.com/mono/apps/b deps=//:go-workspace,example.com/mono/libs/greet,rsc.io/quote/v3",
        "apps/b:vet go_vet srcs=main.go deps=//:go-workspace,example.com/mono/libs/greet,rsc.io/quote/v3",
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
    try expectSummary(&work, &.{}, &.{
        ":go-workspace go_workspace srcs=app/go.mod,app/go.sum,go.work,go.work.sum,greet/go.mod,util/go.mod",
        ":go-deps go_deps globs=app/*.go,greet/*.go,util/strs/*.go files=app/main.go,greet/greet.go,util/strs/strs.go deps=//:go-workspace",
        ":go-deps-check go_deps_check srcs=sindri-go-deps.json globs=app/*.go,greet/*.go,util/strs/*.go files=app/main.go,greet/greet.go,sindri-go-deps.json,util/strs/strs.go deps=//:go-workspace",
        "app:app go_binary srcs=main.go provides=example.com/app deps=//:go-workspace,example.com/greet,rsc.io/quote/v3",
        "app:vet go_vet srcs=main.go deps=//:go-workspace,example.com/greet,rsc.io/quote/v3",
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

test "a store that lists every lock file of the workspace is named in go_workspace attrs" {
    const complete = [_]sync.Store{.{ .name = "go_modules", .lockfile = "go.work.sum", .lockfiles = &.{ "go.work.sum", "app/go.sum" } }};
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var message: []const u8 = "";
    const targets = try run(a, &work, &complete, &message);
    try testing.expectEqualStrings("go_workspace", targets[0].rule);
    try testing.expectEqualStrings("go_modules", targets[0].attrs[0].value);
    const other = try run(a, &single, &.{.{ .name = "single", .lockfile = "go.sum" }}, &message);
    try testing.expectEqualStrings("single", other[0].attrs[0].value);
    const unrelated = try run(a, &single, &.{.{ .name = "elsewhere", .lockfile = "x/go.sum" }}, &message);
    try testing.expectEqual(@as(usize, 0), unrelated[0].attrs.len);
}

test "a store that misses one of the workspace's lock files fails" {
    try expectFailure(&work, &.{.{ .name = "go_modules", .lockfile = "go.work.sum" }}, "store \"go_modules\" must list \"app/go.sum\": the Go workspace at the root pins modules in it");
    try expectFailure(&work, &.{
        .{ .name = "one", .lockfile = "go.work.sum" },
        .{ .name = "two", .lockfile = "app/go.sum" },
    }, "the Go workspace at the root is pinned by both store \"one\" and store \"two\"; list its lock files in one store");
}

test "the resolve request parses stores with and without lockfiles" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const files = try std.json.Stringify.valueAlloc(a, work, .{});
    const missing = try std.fmt.allocPrint(a, "{{\"protocol\":1,\"request\":\"resolve\",\"files\":{s},\"stores\":[{{\"name\":\"go_modules\",\"lockfile\":\"go.work.sum\"}}]}}", .{files});
    try testing.expectEqualStrings("{\"error\":\"store \\\"go_modules\\\" must list \\\"app/go.sum\\\": the Go workspace at the root pins modules in it\"}", try root.resolve(a, missing));
    const complete = try std.fmt.allocPrint(a, "{{\"protocol\":1,\"request\":\"resolve\",\"files\":{s},\"stores\":[{{\"name\":\"go_modules\",\"lockfile\":\"go.work.sum\",\"lockfiles\":[\"go.work.sum\",\"app/go.sum\"]}}]}}", .{files});
    const out = try root.resolve(a, complete);
    try testing.expect(std.mem.startsWith(u8, out, "{\"protocol\":1,\"packages\":[{\"dir\":\"\",\"targets\":[{\"rule\":\"go_workspace\",\"name\":\"go-workspace\",\"srcs\":[\"app/go.mod\",\"app/go.sum\",\"go.work\",\"go.work.sum\",\"greet/go.mod\",\"util/go.mod\"],\"globs\":[],\"files\":[\"app/go.mod\",\"app/go.sum\",\"go.work\",\"go.work.sum\",\"greet/go.mod\",\"util/go.mod\"],\"provides\":[],\"deps\":[],\"attrs\":{\"store\":\"go_modules\"}}"));
    try testing.expectEqualStrings("{\"protocol\":1,\"files\":[\"**/*.go\",\"**/go.mod\",\"**/go.sum\",\"**/go.work\",\"**/go.work.sum\"]}", try root.resolve(a, "{\"protocol\":1,\"request\":\"files\"}"));
}

test "go.work errors: a use without go.mod, a replace outside the workspace, a malformed go.mod" {
    try expectFailure(&.{
        .{ .path = "go.work", .contents = "go 1.23\nuse ./missing\n" },
    }, &.{}, "go.work:2: use ./missing: missing/go.mod does not exist");
    try expectFailure(&.{
        .{ .path = "svc/go.mod", .contents = "module example.com/svc\nreplace example.com/x => ../../x\n" },
    }, &.{}, "svc/go.mod:2: replacement directory ../../x leaves the Go workspace at svc");
    try expectFailure(&.{
        .{ .path = "svc/go.mod", .contents = "module example.com/svc\nrequire (\n" },
    }, &.{}, "svc/go.mod:2: require block is not closed");
}

test "embeds become globs and drop files except on fmt targets; reserved names get a suffix; import C is skipped" {
    try expectSummary(&.{
        .{ .path = "go.mod", .contents = "module example.com/m\n" },
        .{ .path = "web/web.go", .contents = "package web\n\nimport (\n\t\"C\"\n\t\"embed\"\n)\n\n//go:embed static all:tmpl\nvar fs embed.FS\n" },
        .{ .path = "test/test.go", .contents = "package test\n" },
    }, &.{}, &.{
        ":go-workspace go_workspace srcs=go.mod",
        ":go-deps go_deps globs=test/*.go,web/*.go files=test/test.go,web/web.go deps=//:go-workspace",
        ":go-deps-check go_deps_check srcs=sindri-go-deps.json globs=test/*.go,web/*.go files=sindri-go-deps.json,test/test.go,web/web.go deps=//:go-workspace",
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

test "a local replace target without go.mod fails naming the file and line" {
    try expectFailure(&.{
        .{ .path = "svc/go.mod", .contents = "module example.com/svc\n\nreplace example.com/lib => ./local\n" },
    }, &.{}, "svc/go.mod:3: replacement directory ./local: svc/local/go.mod does not exist");
}

test "go-deps and go-deps-check also read the packages of a local replace target, which stays its own root" {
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
    }, &.{}, &message);
    var lines: std.ArrayList([]const u8) = .empty;
    for (try summary(a, targets)) |line| {
        if (std.mem.find(u8, line, " go_workspace ") != null or std.mem.find(u8, line, " go_deps") != null) try lines.append(a, line);
    }
    try testing.expectEqualDeep(@as([]const []const u8, &.{
        "svc:go-workspace go_workspace srcs=go.mod,lib/go.mod",
        "svc:go-deps go_deps globs=*.go,lib/*.go,lib/sub/*.go files=lib/lib.go,lib/sub/sub.go,main.go deps=//svc:go-workspace",
        "svc:go-deps-check go_deps_check srcs=sindri-go-deps.json globs=*.go,lib/*.go,lib/sub/*.go files=lib/lib.go,lib/sub/sub.go,main.go,sindri-go-deps.json deps=//svc:go-workspace",
        "svc/lib:go-workspace go_workspace srcs=go.mod",
        "svc/lib:go-deps go_deps globs=*.go,sub/*.go files=lib.go,sub/sub.go deps=//svc/lib:go-workspace",
        "svc/lib:go-deps-check go_deps_check srcs=sindri-go-deps.json globs=*.go,sub/*.go files=lib.go,sindri-go-deps.json,sub/sub.go deps=//svc/lib:go-workspace",
    }), lines.items);
    for (targets) |t| {
        if (std.mem.eql(u8, t.dir, "svc/lib/sub") and std.mem.eql(u8, t.name, "sub")) {
            try testing.expectEqualStrings("svc/lib", t.deps[0].target.dir);
        }
    }
}
