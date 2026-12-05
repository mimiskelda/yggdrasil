const std = @import("std");
const Allocator = std.mem.Allocator;
const label = @import("label.zig");

pub const PatternError = error{InvalidPattern} || Allocator.Error;

pub const TargetSpec = union(enum) {
    all,
    name: []const u8,
};

pub const Pattern = struct {
    raw: []const u8,
    exclude: bool,
    segments: []const []const u8,
    recursive: bool,
    target: TargetSpec,
    explicit: bool,

    pub fn literalPackage(self: Pattern, allocator: Allocator) Allocator.Error!?[]u8 {
        if (self.recursive or self.hasWildcard()) return null;
        return try std.mem.join(allocator, "/", self.segments);
    }

    pub fn matchesPackage(self: Pattern, pkg: []const u8) bool {
        var it = segmentIterator(pkg);
        for (self.segments) |seg| {
            const actual = it.next() orelse return false;
            if (!segmentMatches(seg, actual)) return false;
        }
        return self.recursive or it.next() == null;
    }

    pub fn mayContain(self: Pattern, dir: []const u8) bool {
        var it = segmentIterator(dir);
        var i: usize = 0;
        while (it.next()) |actual| : (i += 1) {
            if (i >= self.segments.len) return self.recursive;
            if (!segmentMatches(self.segments[i], actual)) return false;
        }
        return true;
    }

    pub fn excludesSubtree(self: Pattern, dir: []const u8) bool {
        return self.exclude and self.recursive and self.target == .all and self.matchesPackage(dir);
    }

    pub fn matchesTarget(self: Pattern, pkg: []const u8, name: []const u8, named_only: bool) bool {
        if (named_only and !self.explicit) return false;
        if (!self.matchesPackage(pkg)) return false;
        return switch (self.target) {
            .all => true,
            .name => |n| std.mem.eql(u8, n, name),
        };
    }

    pub fn format(self: Pattern, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.exclude) try writer.writeByte('-');
        try writer.writeAll("//");
        for (self.segments, 0..) |seg, i| {
            if (i != 0) try writer.writeByte('/');
            try writer.writeAll(seg);
        }
        if (self.recursive) {
            if (self.segments.len != 0) try writer.writeByte('/');
            try writer.writeAll("...");
        }
        try writer.writeByte(':');
        switch (self.target) {
            .all => try writer.writeAll("all"),
            .name => |n| try writer.writeAll(n),
        }
    }

    pub fn canonicalAlloc(self: Pattern, allocator: Allocator) Allocator.Error![]u8 {
        return std.fmt.allocPrint(allocator, "{f}", .{self});
    }

    fn hasWildcard(self: Pattern) bool {
        for (self.segments) |seg| {
            if (std.mem.eql(u8, seg, "*")) return true;
        }
        return false;
    }
};

pub fn parse(allocator: Allocator, raw: []const u8, cwd_package: []const u8) PatternError!Pattern {
    const raw_owned = try allocator.dupe(u8, raw);
    var body: []const u8 = raw_owned;
    const exclude = std.mem.startsWith(u8, body, "-");
    if (exclude) body = body[1..];
    if (body.len == 0) return error.InvalidPattern;
    if (body[0] == '@') return error.InvalidPattern;

    const absolute = std.mem.startsWith(u8, body, "//");
    const rest = if (absolute) body[2..] else body;

    const colon = std.mem.indexOfScalar(u8, rest, ':');
    const pkg_part = if (colon) |c| rest[0..c] else rest;
    const target_part: ?[]const u8 = if (colon) |c| rest[c + 1 ..] else null;

    var segments: std.ArrayList([]const u8) = .empty;
    if (!absolute and cwd_package.len != 0) {
        const cwd_owned = try allocator.dupe(u8, cwd_package);
        var it = std.mem.splitScalar(u8, cwd_owned, '/');
        while (it.next()) |seg| {
            if (!isLiteralSegment(seg)) return error.InvalidPattern;
            try segments.append(allocator, seg);
        }
    }

    var recursive = false;
    if (pkg_part.len != 0) {
        var it = std.mem.splitScalar(u8, pkg_part, '/');
        while (it.next()) |seg| {
            if (recursive) return error.InvalidPattern;
            if (std.mem.eql(u8, seg, "...")) {
                recursive = true;
            } else if (std.mem.eql(u8, seg, "*") or isLiteralSegment(seg)) {
                try segments.append(allocator, seg);
            } else {
                return error.InvalidPattern;
            }
        }
    } else if (absolute and target_part == null) {
        return error.InvalidPattern;
    }

    const target: TargetSpec = if (target_part) |t|
        try parseTargetSpec(allocator, t)
    else if (recursive)
        .all
    else blk: {
        if (pkg_part.len == 0) return error.InvalidPattern;
        const basename = segments.items[segments.items.len - 1];
        if (std.mem.eql(u8, basename, "*")) return error.InvalidPattern;
        break :blk .{ .name = basename };
    };

    var pattern: Pattern = .{
        .raw = raw_owned,
        .exclude = exclude,
        .segments = try segments.toOwnedSlice(allocator),
        .recursive = recursive,
        .target = target,
        .explicit = false,
    };
    pattern.explicit = !pattern.recursive and !pattern.hasWildcard() and pattern.target == .name;
    return pattern;
}

pub fn cwdPackage(allocator: Allocator, workspace_root_abs: []const u8, cwd_abs: []const u8) Allocator.Error!?[]u8 {
    var root_segs: std.ArrayList([]const u8) = .empty;
    defer root_segs.deinit(allocator);
    var cwd_segs: std.ArrayList([]const u8) = .empty;
    defer cwd_segs.deinit(allocator);
    try normalizeInto(allocator, workspace_root_abs, &root_segs);
    try normalizeInto(allocator, cwd_abs, &cwd_segs);

    if (cwd_segs.items.len < root_segs.items.len) return null;
    for (root_segs.items, cwd_segs.items[0..root_segs.items.len]) |a, b| {
        if (!std.mem.eql(u8, a, b)) return null;
    }
    return try std.mem.join(allocator, "/", cwd_segs.items[root_segs.items.len..]);
}

fn normalizeInto(allocator: Allocator, path: []const u8, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            _ = out.pop();
            continue;
        }
        try out.append(allocator, seg);
    }
}

fn parseTargetSpec(allocator: Allocator, t: []const u8) PatternError!TargetSpec {
    if (std.mem.eql(u8, t, "all") or std.mem.eql(u8, t, "*")) return .all;
    if (std.mem.indexOfScalar(u8, t, '*') != null) return error.InvalidPattern;
    const as_label = try std.fmt.allocPrint(allocator, "//:{s}", .{t});
    defer allocator.free(as_label);
    _ = label.Label.parseCanonical(as_label) catch |err| switch (err) {
        error.InvalidLabel => return error.InvalidPattern,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return .{ .name = t };
}

fn isLiteralSegment(seg: []const u8) bool {
    if (seg.len == 0) return false;
    if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
    return std.mem.indexOfAny(u8, seg, "*:\\") == null and !std.mem.eql(u8, seg, "...");
}

fn segmentMatches(pattern_seg: []const u8, actual: []const u8) bool {
    return std.mem.eql(u8, pattern_seg, "*") or std.mem.eql(u8, pattern_seg, actual);
}

fn segmentIterator(path: []const u8) SegmentIterator {
    return .{ .inner = std.mem.splitScalar(u8, path, '/'), .empty = path.len == 0 };
}

const SegmentIterator = struct {
    inner: std.mem.SplitIterator(u8, .scalar),
    empty: bool,

    fn next(self: *SegmentIterator) ?[]const u8 {
        if (self.empty) return null;
        return self.inner.next();
    }
};

const testing = std.testing;

fn expectCanonical(raw: []const u8, cwd: []const u8, expected: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try parse(a, raw, cwd);
    try testing.expectEqualStrings(expected, try p.canonicalAlloc(a));
}

test "parse absolute forms" {
    try expectCanonical("//libs/zig/kdl:lib", "", "//libs/zig/kdl:lib");
    try expectCanonical("//apps/api", "", "//apps/api:api");
    try expectCanonical("//apps/api:all", "", "//apps/api:all");
    try expectCanonical("//apps/api:*", "", "//apps/api:all");
    try expectCanonical("//apps/...", "", "//apps/...:all");
    try expectCanonical("//apps/...:all", "", "//apps/...:all");
    try expectCanonical("//apps/...:*", "", "//apps/...:all");
    try expectCanonical("//apps/...:test", "", "//apps/...:test");
    try expectCanonical("//...", "", "//...:all");
    try expectCanonical("//...:lint", "", "//...:lint");
    try expectCanonical("//:all", "", "//:all");
    try expectCanonical("//:release-config", "", "//:release-config");
    try expectCanonical("//apps/api:x", "libs/zig", "//apps/api:x");
}

test "parse fields of absolute patterns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const p = try parse(a, "//stacks/projects/*/aws/prod/...", "");
    try testing.expect(!p.exclude);
    try testing.expect(p.recursive);
    try testing.expect(!p.explicit);
    try testing.expect(p.target == .all);
    try testing.expectEqual(@as(usize, 5), p.segments.len);
    try testing.expectEqualStrings("*", p.segments[2]);
    try testing.expectEqualStrings("//stacks/projects/*/aws/prod/...", p.raw);

    const root = try parse(a, "//:all", "");
    try testing.expectEqual(@as(usize, 0), root.segments.len);
    try testing.expect(!root.recursive);

    const named = try parse(a, "//a/b:c", "");
    try testing.expect(named.explicit);
    try testing.expectEqualStrings("c", named.target.name);
}

test "parse relative forms against the current package" {
    try expectCanonical(":plan", "stacks/projects", "//stacks/projects:plan");
    try expectCanonical(":all", "stacks/projects", "//stacks/projects:all");
    try expectCanonical("ledger/aws:plan", "stacks/projects", "//stacks/projects/ledger/aws:plan");
    try expectCanonical("ledger/aws", "stacks/projects", "//stacks/projects/ledger/aws:aws");
    try expectCanonical("...", "stacks/projects", "//stacks/projects/...:all");
    try expectCanonical("ledger/...", "stacks/projects", "//stacks/projects/ledger/...:all");
    try expectCanonical("*/aws:plan", "stacks/projects", "//stacks/projects/*/aws:plan");
    try expectCanonical(":x", "", "//:x");
    try expectCanonical("...", "", "//...:all");
    try expectCanonical("apps/api", "", "//apps/api:api");
}

test "parse exclusion patterns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const p = try parse(a, "-//stacks/projects/ledger/...", "");
    try testing.expect(p.exclude);
    try testing.expectEqualStrings("-//stacks/projects/ledger/...", p.raw);
    try testing.expectEqualStrings("-//stacks/projects/ledger/...:all", try p.canonicalAlloc(a));

    const rel = try parse(a, "-ledger/...", "stacks/projects");
    try testing.expect(rel.exclude);
    try testing.expectEqualStrings("-//stacks/projects/ledger/...:all", try rel.canonicalAlloc(a));

    const named = try parse(a, "-:plan", "x");
    try testing.expect(named.exclude and named.explicit);
}

test "reject invalid patterns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad = [_][]const u8{
        "",
        "-",
        "//",
        "-//",
        "@repo//pkg:x",
        "@repo//...",
        "//foo*/bar:x",
        "//a/b*",
        "//a/**",
        "//a/**/b:x",
        "//.../a",
        "//a/.../b:x",
        "//a/./b:x",
        "//a/../b:x",
        "..",
        "./x:y",
        "//a//b:x",
        "///a:x",
        "//a/:x",
        "//a:",
        "//a:b:c",
        "//a:b/c",
        "//a:b*",
        "//a/*",
        "*",
        "//a\\b:x",
    };
    for (bad) |raw| {
        if (parse(a, raw, "")) |p| {
            std.debug.print("unexpectedly parsed '{s}' as {f}\n", .{ raw, p });
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.InvalidPattern, err);
    }
    try testing.expectError(error.InvalidPattern, parse(a, ":x", "a/../b"));
    _ = try parse(a, "//a:x", "a/../b");
}

test "explicit only for literal single targets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { raw: []const u8, explicit: bool }{
        .{ .raw = "//a/b:c", .explicit = true },
        .{ .raw = "//a/b", .explicit = true },
        .{ .raw = "//:c", .explicit = true },
        .{ .raw = ":c", .explicit = true },
        .{ .raw = "//a/b:all", .explicit = false },
        .{ .raw = "//a/b:*", .explicit = false },
        .{ .raw = "//a/...:c", .explicit = false },
        .{ .raw = "//a/*/b:c", .explicit = false },
        .{ .raw = "//...", .explicit = false },
    };
    for (cases) |c| {
        const p = try parse(a, c.raw, "x");
        try testing.expectEqual(c.explicit, p.explicit);
    }
}

test "literalPackage" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("a/b", (try (try parse(a, "//a/b:all", "")).literalPackage(a)).?);
    try testing.expectEqualStrings("", (try (try parse(a, "//:x", "")).literalPackage(a)).?);
    try testing.expectEqualStrings("s/p", (try (try parse(a, ":x", "s/p")).literalPackage(a)).?);
    try testing.expect((try (try parse(a, "//a/...", "")).literalPackage(a)) == null);
    try testing.expect((try (try parse(a, "//a/*:x", "")).literalPackage(a)) == null);
}

test "matchesPackage" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const exact = try parse(a, "//a/b:all", "");
    try testing.expect(exact.matchesPackage("a/b"));
    try testing.expect(!exact.matchesPackage("a"));
    try testing.expect(!exact.matchesPackage("a/b/c"));
    try testing.expect(!exact.matchesPackage("a/bc"));
    try testing.expect(!exact.matchesPackage(""));

    const rec = try parse(a, "//a/...", "");
    try testing.expect(rec.matchesPackage("a"));
    try testing.expect(rec.matchesPackage("a/b"));
    try testing.expect(rec.matchesPackage("a/b/c"));
    try testing.expect(!rec.matchesPackage("ab"));
    try testing.expect(!rec.matchesPackage(""));
    try testing.expect(!rec.matchesPackage("b/a"));

    const everything = try parse(a, "//...", "");
    try testing.expect(everything.matchesPackage(""));
    try testing.expect(everything.matchesPackage("x/y/z"));

    const root_only = try parse(a, "//:all", "");
    try testing.expect(root_only.matchesPackage(""));
    try testing.expect(!root_only.matchesPackage("x"));

    const wild = try parse(a, "//stacks/projects/*/aws/prod/...", "");
    try testing.expect(wild.matchesPackage("stacks/projects/ledger/aws/prod"));
    try testing.expect(wild.matchesPackage("stacks/projects/ledger/aws/prod/us-east-1"));
    try testing.expect(!wild.matchesPackage("stacks/projects/ledger/aws/dev/us-east-1"));
    try testing.expect(!wild.matchesPackage("stacks/projects/aws/prod"));
    try testing.expect(!wild.matchesPackage("stacks/projects/ledger/aws"));

    const wild_exact = try parse(a, "//stacks/projects/ledger/aws/*/us-east-1:plan", "");
    try testing.expect(wild_exact.matchesPackage("stacks/projects/ledger/aws/prod/us-east-1"));
    try testing.expect(wild_exact.matchesPackage("stacks/projects/ledger/aws/dev/us-east-1"));
    try testing.expect(!wild_exact.matchesPackage("stacks/projects/ledger/aws/prod/eu-west-1"));
    try testing.expect(!wild_exact.matchesPackage("stacks/projects/ledger/aws/us-east-1"));
}

test "mayContain prunes walks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const wild = try parse(a, "//stacks/projects/*/aws/prod/...", "");
    try testing.expect(wild.mayContain(""));
    try testing.expect(wild.mayContain("stacks"));
    try testing.expect(wild.mayContain("stacks/projects"));
    try testing.expect(wild.mayContain("stacks/projects/ledger"));
    try testing.expect(wild.mayContain("stacks/projects/ledger/aws/prod"));
    try testing.expect(wild.mayContain("stacks/projects/ledger/aws/prod/us-east-1/deep"));
    try testing.expect(!wild.mayContain("apps"));
    try testing.expect(!wild.mayContain("stacks/modules"));
    try testing.expect(!wild.mayContain("stacks/projects/ledger/gcp"));
    try testing.expect(!wild.mayContain("stacks/projects/ledger/aws/dev"));

    const exact = try parse(a, "//a/b:x", "");
    try testing.expect(exact.mayContain(""));
    try testing.expect(exact.mayContain("a"));
    try testing.expect(exact.mayContain("a/b"));
    try testing.expect(!exact.mayContain("a/b/c"));
    try testing.expect(!exact.mayContain("a/c"));

    const root_only = try parse(a, "//:all", "");
    try testing.expect(root_only.mayContain(""));
    try testing.expect(!root_only.mayContain("apps"));

    const everything = try parse(a, "//...", "");
    try testing.expect(everything.mayContain("any/where/at/all"));
}

test "excludesSubtree only for recursive :all exclusions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ex = try parse(a, "-//stacks/projects/ledger/...", "");
    try testing.expect(ex.excludesSubtree("stacks/projects/ledger"));
    try testing.expect(ex.excludesSubtree("stacks/projects/ledger/aws/prod"));
    try testing.expect(!ex.excludesSubtree("stacks/projects"));
    try testing.expect(!ex.excludesSubtree("stacks/projects/billing"));

    const wild = try parse(a, "-//stacks/projects/*/aws/dev/...", "");
    try testing.expect(wild.excludesSubtree("stacks/projects/ledger/aws/dev/us-east-1"));
    try testing.expect(!wild.excludesSubtree("stacks/projects/ledger/aws/prod"));

    try testing.expect(!(try parse(a, "-//stacks/...:plan", "")).excludesSubtree("stacks/x"));
    try testing.expect(!(try parse(a, "-//stacks:all", "")).excludesSubtree("stacks"));
    try testing.expect(!(try parse(a, "//stacks/...", "")).excludesSubtree("stacks"));
}

test "matchesTarget and named-only targets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const all = try parse(a, "//a/...", "");
    try testing.expect(all.matchesTarget("a/b", "build", false));
    try testing.expect(!all.matchesTarget("a/b", "deploy", true));
    try testing.expect(!all.matchesTarget("c", "build", false));

    const named_rec = try parse(a, "//a/...:plan", "");
    try testing.expect(named_rec.matchesTarget("a/x/y", "plan", false));
    try testing.expect(!named_rec.matchesTarget("a/x/y", "apply", false));
    try testing.expect(!named_rec.matchesTarget("a/x/y", "plan", true));

    const pkg_all = try parse(a, "//a:all", "");
    try testing.expect(pkg_all.matchesTarget("a", "anything", false));
    try testing.expect(!pkg_all.matchesTarget("a", "deploy", true));

    const wild = try parse(a, "//a/*:deploy", "");
    try testing.expect(wild.matchesTarget("a/b", "deploy", false));
    try testing.expect(!wild.matchesTarget("a/b", "deploy", true));

    const explicit = try parse(a, "//a:deploy", "");
    try testing.expect(explicit.matchesTarget("a", "deploy", true));
    try testing.expect(explicit.matchesTarget("a", "deploy", false));
    try testing.expect(!explicit.matchesTarget("a", "build", false));
    try testing.expect(!explicit.matchesTarget("a/b", "deploy", true));

    const shorthand = try parse(a, "//apps/api", "");
    try testing.expect(shorthand.matchesTarget("apps/api", "api", true));

    try testing.expect(!(try parse(a, "-//a/...", "")).matchesTarget("a", "deploy", true));
    try testing.expect((try parse(a, "-//a:deploy", "")).matchesTarget("a", "deploy", true));

    const shadow = try parse(a, "//a:all", "");
    try testing.expect(shadow.target == .all);
    try testing.expect(shadow.matchesTarget("a", "other", false));
}

test "cwdPackage" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("", (try cwdPackage(a, "/ws", "/ws")).?);
    try testing.expectEqualStrings("", (try cwdPackage(a, "/ws/", "/ws")).?);
    try testing.expectEqualStrings("stacks/projects", (try cwdPackage(a, "/ws", "/ws/stacks/projects")).?);
    try testing.expectEqualStrings("stacks/projects", (try cwdPackage(a, "/ws", "/ws//stacks/./projects/")).?);
    try testing.expectEqualStrings("a", (try cwdPackage(a, "/ws", "/ws/a/b/..")).?);
    try testing.expectEqualStrings("ws/a", (try cwdPackage(a, "/", "/ws/a")).?);
    try testing.expect((try cwdPackage(a, "/ws", "/wsx/a")) == null);
    try testing.expect((try cwdPackage(a, "/ws", "/other")) == null);
    try testing.expect((try cwdPackage(a, "/ws/a", "/ws")) == null);
    try testing.expect((try cwdPackage(a, "/ws", "/ws/..")) == null);
}
