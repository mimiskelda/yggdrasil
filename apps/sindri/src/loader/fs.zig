const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const glob_match = @import("glob_match.zig");

pub const workspace_filename = "WORKSPACE.kdl";
pub const build_filename = "BUILD.kdl";
pub const max_kdl_bytes = 16 * 1024 * 1024;

pub const DiscoveryError = error{
    WorkspaceNotFound,
} || Allocator.Error || Io.Dir.AccessError || Io.Dir.OpenError || Io.Dir.RealPathFileAllocError;

pub fn isCleanRelativePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

pub fn isWithinRoot(root_real: []const u8, real: []const u8) bool {
    if (std.mem.eql(u8, root_real, "/")) return real.len > 1 and real[0] == '/';
    return real.len > root_real.len + 1 and std.mem.startsWith(u8, real, root_real) and real[root_real.len] == '/';
}

pub fn findWorkspaceRoot(io: Io, allocator: Allocator, start_dir: []const u8) DiscoveryError![]u8 {
    const initial = try Io.Dir.cwd().realPathFileAlloc(io, start_dir, allocator);
    defer allocator.free(initial);
    var current: []u8 = try allocator.dupe(u8, initial);
    errdefer allocator.free(current);

    while (true) {
        const candidate = try Io.Dir.path.join(allocator, &.{ current, workspace_filename });
        defer allocator.free(candidate);

        const exists = blk: {
            Io.Dir.accessAbsolute(io, candidate, .{}) catch |err| switch (err) {
                error.FileNotFound => break :blk false,
                else => return err,
            };
            break :blk true;
        };

        if (exists) {
            return current;
        }

        const parent = Io.Dir.path.dirname(current) orelse return error.WorkspaceNotFound;
        if (std.mem.eql(u8, parent, current)) {
            return error.WorkspaceNotFound;
        }

        const next = try allocator.dupe(u8, parent);
        allocator.free(current);
        current = next;
    }
}

pub fn expandGlob(
    io: Io,
    allocator: Allocator,
    pkg_dir: Io.Dir,
    pattern: []const u8,
    excludes: []const []const u8,
) ![]const []const u8 {
    const scope = walkScope(pattern);
    var segs = std.mem.splitScalar(u8, scope.prefix, '/');
    while (segs.next()) |seg| if (glob_match.isSkippedDirName(seg)) return &.{};
    var end: usize = 0;
    while (end < scope.prefix.len) {
        end = std.mem.findScalarPos(u8, scope.prefix, end + 1, '/') orelse scope.prefix.len;
        const st = pkg_dir.statFile(io, scope.prefix[0..end], .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return &.{},
            else => return err,
        };
        if (st.kind == .directory) continue;
        const last = end == scope.prefix.len;
        const is_file = st.kind == .file or (st.kind == .sym_link and !try isDirSymlink(io, pkg_dir, scope.prefix));
        if (last and is_file and glob_match.match(pattern, scope.prefix) and !matchesAny(excludes, scope.prefix)) {
            const one = try allocator.alloc([]const u8, 1);
            errdefer allocator.free(one);
            one[0] = try allocator.dupe(u8, scope.prefix);
            return one;
        }
        return &.{};
    }
    var owned_dir: ?Io.Dir = null;
    defer if (owned_dir) |*d| d.close(io);
    const walk_dir = if (scope.prefix.len == 0) pkg_dir else blk: {
        owned_dir = pkg_dir.openDir(io, scope.prefix, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return &.{},
            else => return err,
        };
        break :blk owned_dir.?;
    };

    var walker = try walk_dir.walkSelectively(allocator);
    defer walker.deinit();

    var matches: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (matches.items) |p| allocator.free(p);
        matches.deinit(allocator);
    }

    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => {
                if (scope.max_depth) |max| if (entry.depth() >= max) continue;
                if (!glob_match.isSkippedDirName(entry.basename)) try walker.enter(io, entry);
                continue;
            },
            .file, .sym_link => {},
            else => continue,
        }

        const rel = if (scope.prefix.len == 0)
            try allocator.dupe(u8, entry.path)
        else
            try std.mem.concat(allocator, u8, &.{ scope.prefix, "/", entry.path });
        errdefer allocator.free(rel);
        if (Io.Dir.path.sep != '/') {
            std.mem.replaceScalar(u8, rel, Io.Dir.path.sep, '/');
        }

        if (glob_match.match(pattern, rel) and !matchesAny(excludes, rel) and
            (entry.kind == .file or !try isDirSymlink(io, entry.dir, entry.basename)))
        {
            try matches.append(allocator, rel);
        } else {
            allocator.free(rel);
        }
    }

    std.mem.sort([]const u8, matches.items, {}, lessThanStr);
    return try matches.toOwnedSlice(allocator);
}

const WalkScope = struct {
    prefix: []const u8,
    max_depth: ?usize,
};

fn walkScope(pattern: []const u8) WalkScope {
    var prefix_end: usize = 0;
    var it = std.mem.splitScalar(u8, pattern, '/');
    var rest_start: usize = 0;
    while (it.next()) |seg| {
        if (it.index == null) break;
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..") or std.mem.findAny(u8, seg, "*?[]{}\\") != null) break;
        prefix_end = rest_start + seg.len;
        rest_start = it.index.?;
    }
    const rest = pattern[rest_start..];
    var depth: usize = 0;
    var segs = std.mem.splitScalar(u8, rest, '/');
    while (segs.next()) |seg| {
        if (std.mem.eql(u8, seg, "**")) return .{ .prefix = pattern[0..prefix_end], .max_depth = null };
        if (seg.len > 0) depth += 1;
    }
    return .{ .prefix = pattern[0..prefix_end], .max_depth = depth };
}

test "walkScope starts at the literal directories and bounds the depth" {
    const cases = [_]struct { []const u8, []const u8, ?usize }{
        .{ "src/**/*.zig", "src", null },
        .{ "libs/rust/*/Cargo.toml", "libs/rust", 2 },
        .{ "*.ts", "", 1 },
        .{ "**", "", null },
        .{ ".github/workflows/*.yaml", ".github/workflows", 1 },
        .{ "a/b/c.txt", "a/b", 1 },
        .{ "a/*/b/**", "a", null },
        .{ "../x/*.ts", "", 3 },
    };
    for (cases) |c| {
        const got = walkScope(c[0]);
        try std.testing.expectEqualStrings(c[1], got.prefix);
        try std.testing.expectEqual(c[2], got.max_depth);
    }
}

fn matchesAny(patterns: []const []const u8, path: []const u8) bool {
    for (patterns) |p| if (glob_match.match(p, path)) return true;
    return false;
}

fn isDirSymlink(io: Io, dir: Io.Dir, name: []const u8) !bool {
    const st = dir.statFile(io, name, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return st.kind == .directory;
}

pub fn lessThanStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub fn isExecutableMode(perms: Io.File.Permissions) bool {
    if (!Io.File.Permissions.has_executable_bit) return false;
    return (perms.toMode() & 0o111) != 0;
}

pub fn isBuildFile(path: []const u8) bool {
    return std.mem.eql(u8, path, build_filename) or std.mem.endsWith(u8, path, "/" ++ build_filename);
}

pub fn isNormalizedDir(dir: []const u8) bool {
    if (dir.len == 0) return true;
    if (dir[0] == '/' or dir[dir.len - 1] == '/') return false;
    var it = std.mem.splitScalar(u8, dir, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
        if (std.mem.findAny(u8, seg, ":\\") != null) return false;
    }
    return true;
}

pub fn containsStr(list: []const []const u8, s: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, s)) return true;
    return false;
}

test "findWorkspaceRoot walks upward to WORKSPACE.kdl" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = workspace_filename, .data = "workspace \"test\"\n" });
    try tmp.dir.createDirPath(io, "apps/api/src");

    const expected_root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(expected_root);

    const nested_dir = try tmp.dir.realPathFileAlloc(io, "apps/api/src", gpa);
    defer gpa.free(nested_dir);

    const found = try findWorkspaceRoot(io, gpa, nested_dir);
    defer gpa.free(found);

    try std.testing.expectEqualStrings(expected_root, found);
}

test "expandGlob returns lexicographically sorted relative paths" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "src/b");
    try tmp.dir.createDirPath(io, "src/a");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/z.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/b/two.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a/one.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a/ignore.txt", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "README.md", .data = "" });

    const paths = try expandGlob(io, gpa, tmp.dir, "src/**/*.zig", &.{});
    defer {
        for (paths) |p| gpa.free(p);
        gpa.free(paths);
    }

    try std.testing.expectEqual(@as(usize, 3), paths.len);
    try std.testing.expectEqualStrings("src/a/one.zig", paths[0]);
    try std.testing.expectEqualStrings("src/b/two.zig", paths[1]);
    try std.testing.expectEqualStrings("src/z.zig", paths[2]);
}

test "expandGlob skips node_modules, sindri-out, directory symlinks and excluded paths" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "pkg/node_modules/dep");
    try tmp.dir.createDirPath(io, "pkg/dist");
    try tmp.dir.createDirPath(io, "sindri-out");
    try tmp.dir.createDirPath(io, "shared");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/index.ts", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/node_modules/dep/index.js", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/dist/index.js", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sindri-out/out.txt", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "shared/a.ts", .data = "" });
    try tmp.dir.symLink(io, "../shared", "pkg/linked-dir", .{ .is_directory = true });
    try tmp.dir.symLink(io, "../shared/a.ts", "pkg/linked-file.ts", .{});
    try tmp.dir.symLink(io, "missing.ts", "pkg/dangling.ts", .{});

    const paths = try expandGlob(io, gpa, tmp.dir, "**", &.{ "**/dist/**", "shared/**" });
    defer {
        for (paths) |p| gpa.free(p);
        gpa.free(paths);
    }

    try std.testing.expectEqual(@as(usize, 3), paths.len);
    try std.testing.expectEqualStrings("pkg/dangling.ts", paths[0]);
    try std.testing.expectEqualStrings("pkg/index.ts", paths[1]);
    try std.testing.expectEqualStrings("pkg/linked-file.ts", paths[2]);
}

test "expandGlob with a literal prefix or a bounded depth finds the same files" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "libs/rust/a/Cargo.toml", "libs/rust/a/src/Cargo.toml", "libs/rust/b/Cargo.toml", "libs/Cargo.toml", "top.ts", "deep/x.ts", "libs/node_modules/m/Cargo.toml" }) |f| {
        if (Io.Dir.path.dirname(f)) |d| try tmp.dir.createDirPath(io, d);
        try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "" });
    }
    try tmp.dir.symLink(io, "deep", "linked", .{ .is_directory = true });
    try tmp.dir.symLink(io, "x.ts", "deep/linked-file.ts", .{});
    const Case = struct { []const u8, []const []const u8 };
    for ([_]Case{
        .{ "libs/rust/*/Cargo.toml", &.{ "libs/rust/a/Cargo.toml", "libs/rust/b/Cargo.toml" } },
        .{ "libs/**/Cargo.toml", &.{ "libs/Cargo.toml", "libs/rust/a/Cargo.toml", "libs/rust/a/src/Cargo.toml", "libs/rust/b/Cargo.toml" } },
        .{ "*.ts", &.{"top.ts"} },
        .{ "missing/*.ts", &.{} },
        .{ "top.ts/*", &.{} },
        .{ "libs/node_modules/*/Cargo.toml", &.{} },
        .{ "top.ts/**", &.{"top.ts"} },
        .{ "linked/*.ts", &.{} },
        .{ "deep/linked-file.ts/**", &.{"deep/linked-file.ts"} },
    }) |c| {
        const paths = try expandGlob(io, gpa, tmp.dir, c[0], &.{});
        defer {
            for (paths) |p| gpa.free(p);
            gpa.free(paths);
        }
        try std.testing.expectEqual(c[1].len, paths.len);
        for (c[1], paths) |want, got| try std.testing.expectEqualStrings(want, got);
    }
}

fn expandAndFree(allocator: Allocator, dir: Io.Dir, pattern: []const u8) !void {
    const paths = try expandGlob(std.testing.io, allocator, dir, pattern, &.{});
    for (paths) |p| allocator.free(p);
    allocator.free(paths);
}

test "expandGlob frees its matches when an allocation fails" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/a");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/z.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a/one.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a/two.zig", .data = "" });

    try std.testing.checkAllAllocationFailures(std.testing.allocator, expandAndFree, .{ tmp.dir, "**/*.zig" });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, expandAndFree, .{ tmp.dir, "src/**/*.zig" });
}
