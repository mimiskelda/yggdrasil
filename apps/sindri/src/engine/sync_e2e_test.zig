const std = @import("std");
const testing = std.testing;
const sync_runner = @import("sync_runner.zig");
const fixture = @import("sync_fixture_resolver");

const Workspace = struct {
    tmp: testing.TmpDir,
    root: [:0]const u8,

    fn init(files: []const [2][]const u8) !Workspace {
        const io = testing.io;
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "resolvers");
        try tmp.dir.writeFile(io, .{ .sub_path = "resolvers/fixture.wasm", .data = fixture.wasm });
        try tmp.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data =
            \\workspace "t"
            \\sync {
            \\    resolver "fixture" wasm="resolvers/fixture.wasm" {
            \\        include "libs/**"
            \\        exclude "libs/vendor/**"
            \\    }
            \\}
            \\
        });
        for (files) |f| try write(tmp.dir, f[0], f[1]);
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator) };
    }

    fn deinit(self: *Workspace) void {
        testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn sync(self: *Workspace, opts: struct { check: bool = false, patterns: []const []const u8 = &.{}, builder: ?sync_runner.ModuleBuilder = null }, out: *std.Io.Writer, diag: *sync_runner.Diagnostic) !sync_runner.Summary {
        return sync_runner.run(testing.io, testing.allocator, .{
            .workspace_root = self.root,
            .patterns = opts.patterns,
            .check = opts.check,
            .module_builder = opts.builder,
            .diagnostic = diag,
            .out = out,
        });
    }

    fn read(self: *Workspace, path: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 20));
    }

    fn expectFile(self: *Workspace, path: []const u8, want: []const u8) !void {
        const got = try self.read(path);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }
};

fn write(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(testing.io, parent);
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

const b_build =
    \\// Hand-written comment.
    \\fixture_lib "b" {
    \\    srcs "b.fixture"
    \\    deps "//libs/old:old" (keep)"//:kept"
    \\}
    \\
;
const opted_out = "package {\n    sync #false\n}\n";

fn standardFiles() [6][2][]const u8 {
    return .{
        .{ "libs/a/a.fixture", "provides key-a\n" },
        .{ "libs/b/b.fixture", "import key-a\nimport left-pad\nrule fixture_lib\n" },
        .{ "libs/b/BUILD.kdl", b_build },
        .{ "libs/c/c.fixture", "import key-a\n" },
        .{ "libs/c/BUILD.kdl", opted_out },
        .{ "libs/vendor/v/v.fixture", "import key-a\n" },
    };
}

const a_synced =
    \\fixture_lib "a" {
    \\    srcs "a.fixture"
    \\}
    \\
;
const b_synced =
    \\// Hand-written comment.
    \\fixture_lib "b" {
    \\    srcs "b.fixture"
    \\    deps (keep)"//:kept" "//libs/a:a"
    \\}
    \\
;

test "sync --check reports drift and writes nothing; sync fixes it; a second sync changes nothing" {
    const files = standardFiles();
    var ws = try Workspace.init(&files);
    defer ws.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();

    const drift = try ws.sync(.{ .check = true }, &out.writer, &diag);
    try testing.expectEqual(2, drift.files);
    try testing.expectEqualStrings(
        \\libs/a/BUILD.kdl (new)
        \\  //libs/a:a: + fixture_lib target
        \\libs/b/BUILD.kdl
        \\  //libs/b:b: - dep //libs/old:old
        \\  //libs/b:b: + dep //libs/a:a
        \\
    , out.written());
    try testing.expectError(error.FileNotFound, ws.read("libs/a/BUILD.kdl"));
    try ws.expectFile("libs/b/BUILD.kdl", b_build);

    out.clearRetainingCapacity();
    const fixed = try ws.sync(.{}, &out.writer, &diag);
    try testing.expectEqual(2, fixed.files);
    try testing.expectEqual(3, fixed.changes);
    try ws.expectFile("libs/a/BUILD.kdl", a_synced);
    try ws.expectFile("libs/b/BUILD.kdl", b_synced);
    try ws.expectFile("libs/c/BUILD.kdl", opted_out);
    try testing.expectError(error.FileNotFound, ws.read("libs/vendor/v/BUILD.kdl"));

    out.clearRetainingCapacity();
    try testing.expectEqual(0, (try ws.sync(.{}, &out.writer, &diag)).files);
    try testing.expectEqual(0, (try ws.sync(.{ .check = true }, &out.writer, &diag)).files);
    try testing.expectEqualStrings("", out.written());
}

test "files the workspace's .gitignore files ignore never reach the resolver" {
    const files = standardFiles();
    var ws = try Workspace.init(&files);
    defer ws.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();
    _ = try ws.sync(.{}, &out.writer, &diag);

    try write(ws.tmp.dir, ".gitignore", "# build output\ndist/\n");
    try write(ws.tmp.dir, "libs/b/.gitignore", "*.gen.fixture\n!keep.gen.fixture\n");
    try write(ws.tmp.dir, "libs/a/dist/types.fixture", "import key-a\n");
    try write(ws.tmp.dir, "libs/a/dist/nested/more.fixture", "import key-a\n");
    try write(ws.tmp.dir, "libs/b/out.gen.fixture", "import key-a\n");
    try write(ws.tmp.dir, "libs/b/sub/deep.gen.fixture", "import key-a\n");
    out.clearRetainingCapacity();
    try testing.expectEqual(0, (try ws.sync(.{ .check = true }, &out.writer, &diag)).files);
    try testing.expectEqualStrings("", out.written());

    try write(ws.tmp.dir, "libs/b/keep.gen.fixture", "import key-a\n");
    const drift = try ws.sync(.{ .check = true }, &out.writer, &diag);
    try testing.expectEqual(1, drift.files);
    try testing.expect(std.mem.startsWith(u8, out.written(), "libs/b/BUILD.kdl\n"));
}

test "sync patterns limit which targets are written" {
    const files = standardFiles();
    var ws = try Workspace.init(&files);
    defer ws.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();

    const summary = try ws.sync(.{ .patterns = &.{ "//libs/...", "-//libs/a:all" } }, &out.writer, &diag);
    try testing.expectEqual(1, summary.files);
    try testing.expectError(error.FileNotFound, ws.read("libs/a/BUILD.kdl"));
    try ws.expectFile("libs/b/BUILD.kdl", b_synced);
}

test "a resolver's error or trap fails sync with its message and writes nothing" {
    const cases = [_]struct { contents: []const u8, err: anyerror, msg: []const u8 }{
        .{ .contents = "error cannot parse d.fixture\n", .err = error.ResolverFailed, .msg = "resolver \"fixture\" failed: cannot parse d.fixture" },
        .{ .contents = "crash out of cheese\n", .err = error.ResolverTrapped, .msg = "resolver \"fixture\" failed: out of cheese" },
    };
    for (cases) |case| {
        var ws = try Workspace.init(&.{
            .{ "libs/b/b.fixture", "import key-a\n" },
            .{ "libs/b/BUILD.kdl", b_build },
            .{ "libs/d/d.fixture", case.contents },
        });
        defer ws.deinit();
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var diag = sync_runner.Diagnostic.init(testing.allocator);
        defer diag.deinit();

        try testing.expectError(case.err, ws.sync(.{}, &out.writer, &diag));
        try testing.expectEqualStrings(case.msg, diag.get().?);
        try ws.expectFile("libs/b/BUILD.kdl", b_build);
    }
}

test "a later package's error leaves the earlier packages' BUILD.kdl untouched" {
    var ws = try Workspace.init(&.{
        .{ "libs/a/a.fixture", "provides key-a\n" },
        .{ "libs/b/b.fixture", "import key-a\n" },
        .{ "libs/b/BUILD.kdl", b_build },
        .{ "libs/c/c.fixture", "import key-a\n" },
        .{ "libs/c/BUILD.kdl", "fixture_lib \"c\" { deps (kep)\":x\" }\n" },
    });
    defer ws.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();

    try testing.expectError(error.InvalidBuildFile, ws.sync(.{}, &out.writer, &diag));
    try testing.expectEqualStrings("libs/c/BUILD.kdl: target \"c\" has the annotation (kep); sync knows only (keep)", diag.get().?);
    try testing.expectError(error.FileNotFound, ws.read("libs/a/BUILD.kdl"));
    try ws.expectFile("libs/b/BUILD.kdl", b_build);
    try testing.expectEqualStrings("", out.written());
}

test "sync fails without a sync block, and builds every resolver named by a label in one call" {
    var ws = try Workspace.init(&.{.{ "libs/a/a.fixture", "provides key-a\n" }});
    defer ws.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var diag = sync_runner.Diagnostic.init(testing.allocator);
    defer diag.deinit();

    try write(ws.tmp.dir, "WORKSPACE.kdl", "workspace \"t\"\n");
    try testing.expectError(error.NoResolvers, ws.sync(.{}, &out.writer, &diag));

    try write(ws.tmp.dir, "WORKSPACE.kdl",
        \\sync {
        \\    resolver "fixture" wasm="//tools:resolver" {
        \\        include "libs/**"
        \\    }
        \\    resolver "by-path" wasm="resolvers/fixture.wasm" {
        \\        include "apps/**"
        \\    }
        \\    resolver "second" wasm="//tools:second" {
        \\        include "tools/**"
        \\    }
        \\}
        \\
    );
    try testing.expectError(error.ResolverModuleMissing, ws.sync(.{}, &out.writer, &diag));
    try testing.expectEqualStrings("resolver \"fixture\": cannot build //tools:resolver here", diag.get().?);

    const Builder = struct {
        calls: usize = 0,
        labels: std.ArrayList(u8) = .empty,
        fn build(ctx: *anyopaque, a: std.mem.Allocator, labels: []const []const u8, _: ?*sync_runner.Diagnostic) anyerror![]const []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            const paths = try a.alloc([]const u8, labels.len);
            for (labels, paths) |label, *path| {
                try self.labels.print(testing.allocator, "{s};", .{label});
                path.* = "resolvers/fixture.wasm";
            }
            return paths;
        }
    };
    var builder: Builder = .{};
    defer builder.labels.deinit(testing.allocator);
    const summary = try ws.sync(.{ .builder = .{ .ctx = &builder, .buildFn = Builder.build } }, &out.writer, &diag);
    try testing.expectEqual(1, builder.calls);
    try testing.expectEqualStrings("//tools:resolver;//tools:second;", builder.labels.items);
    try testing.expectEqual(1, summary.files);
    try ws.expectFile("libs/a/BUILD.kdl", a_synced);
}
