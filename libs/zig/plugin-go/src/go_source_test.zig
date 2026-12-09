const std = @import("std");
const testing = std.testing;
const go_source = @import("go_source.zig");

fn scan(a: std.mem.Allocator, contents: []const u8) !go_source.Source {
    var message: []const u8 = "";
    return go_source.scan(a, "pkg/x.go", contents, &message);
}

test "imports: single, grouped, named, dot, blank and raw strings; comments mentioning import are skipped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try scan(a,
        \\// Package x does not import "fake/one".
        \\/* import "fake/two" */
        \\package x // import "example.com/x"
        \\
        \\import "fmt"
        \\import (
        \\    // import "fake/three"
        \\    str "strings"
        \\    . "example.com/dot"
        \\    _ `example.com/blank`
        \\    /* "fake/four" */ "C"
        \\)
        \\import ("os"; "io")
        \\
        \\var s = "import \"fake/five\""
        \\
        \\func main() {}
    );
    try testing.expectEqualStrings("x", src.package);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "fmt", "strings", "example.com/dot", "example.com/blank", "C", "os", "io" }), src.imports);
    try testing.expect(src.satisfiable);
}

test "an external test package keeps its own package name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src = try scan(arena.allocator(), "package greet_test\n\nimport \"example.com/greet\"\n");
    try testing.expectEqualStrings("greet_test", src.package);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"example.com/greet"}), src.imports);
}

test "go:build: ignore is unsatisfiable, a platform tag is not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(!(try scan(a, "//go:build ignore\n\npackage main\n")).satisfiable);
    try testing.expect((try scan(a, "//go:build windows\n\npackage x\n")).satisfiable);
    try testing.expect((try scan(a, "// Copyright\n\n//go:build !ignore && (linux || darwin)\n\npackage x\n")).satisfiable);
    try testing.expect(!(try scan(a, "//go:build linux && !linux\n\npackage x\n")).satisfiable);
    try testing.expect((try scan(a, "package x\n\n//go:build ignore\n")).satisfiable);
    try testing.expect((try scan(a, "// x //go:build ignore\npackage x\n")).satisfiable);
}

test "go:build constraint expressions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(try go_source.constraintSatisfiable(a, "ignore || tools"));
    try testing.expect(!try go_source.constraintSatisfiable(a, "ignore && tools"));
    try testing.expect(!try go_source.constraintSatisfiable(a, "(a || b) && !a && !b"));
    try testing.expect(try go_source.constraintSatisfiable(a, "!(a && b)"));
    try testing.expectError(error.InvalidInput, go_source.constraintSatisfiable(a, "a &&"));
    try testing.expectError(error.InvalidInput, go_source.constraintSatisfiable(a, "(a"));
}

test "go:embed patterns, quoted and backquoted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src = try scan(arena.allocator(),
        \\package web
        \\
        \\import "embed"
        \\
        \\//go:embed static "with space.txt" `raw.txt`
        \\//go:embed all:templates
        \\var files embed.FS
        \\
        \\var s = `
        \\//go:embed notreal
        \\`
    );
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "static", "with space.txt", "raw.txt", "all:templates" }), src.embeds);
}

test "a file without a package clause fails naming the file and line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var message: []const u8 = "";
    try testing.expectError(error.InvalidInput, go_source.scan(arena.allocator(), "pkg/x.go", "\n\nfunc main() {}\n", &message));
    try testing.expectEqualStrings("pkg/x.go:3: expected the package clause", message);
}
