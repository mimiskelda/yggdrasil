const std = @import("std");
const Allocator = std.mem.Allocator;
const build_file = @import("../loader/build_file.zig");

pub const Set = std.DynamicBitSetUnmanaged;
pub const Index = u32;

pub const Node = struct {
    label: []const u8,
    package: []const u8 = "",
    srcs: []const []const u8 = &.{},
    deps: []const []const u8 = &.{},
    rule: []const u8 = "",
    providers: []const []const u8 = &.{},
    tags: []const []const u8 = &.{},
    attrs: []const build_file.AttrEntry = &.{},
};

pub const Graph = struct {
    nodes: []const Node,
    index: std.StringHashMapUnmanaged(Index),
    fwd: []const []const Index,
    rev: []const []const Index,

    pub fn init(arena: Allocator, input: []const Node) Allocator.Error!Graph {
        const sorted = try arena.dupe(Node, input);
        std.mem.sort(Node, sorted, {}, nodeLessThan);
        var nodes: std.ArrayList(Node) = .empty;
        for (sorted) |n| {
            if (nodes.items.len > 0 and std.mem.eql(u8, nodes.items[nodes.items.len - 1].label, n.label)) continue;
            try nodes.append(arena, n);
        }

        var index: std.StringHashMapUnmanaged(Index) = .empty;
        try index.ensureTotalCapacity(arena, @intCast(nodes.items.len));
        for (nodes.items, 0..) |n, i| index.putAssumeCapacity(n.label, @intCast(i));

        const fwd = try arena.alloc([]const Index, nodes.items.len);
        var rev_lists = try arena.alloc(std.ArrayList(Index), nodes.items.len);
        for (rev_lists) |*l| l.* = .empty;
        for (nodes.items, 0..) |n, i| {
            var out: std.ArrayList(Index) = .empty;
            for (n.deps) |d| {
                const j = index.get(d) orelse continue;
                try out.append(arena, j);
            }
            std.mem.sort(Index, out.items, {}, std.sort.asc(Index));
            const uniq = dedupSorted(out.items);
            fwd[i] = uniq;
            for (uniq) |j| try rev_lists[j].append(arena, @intCast(i));
        }
        const rev = try arena.alloc([]const Index, nodes.items.len);
        for (rev, rev_lists) |*r, l| r.* = l.items;

        return .{ .nodes = nodes.items, .index = index, .fwd = fwd, .rev = rev };
    }

    pub fn indexOf(self: *const Graph, label: []const u8) ?Index {
        return self.index.get(label);
    }

    pub fn emptySet(self: *const Graph, a: Allocator) Allocator.Error!Set {
        return Set.initEmpty(a, self.nodes.len);
    }

    pub fn fullSet(self: *const Graph, a: Allocator) Allocator.Error!Set {
        return Set.initFull(a, self.nodes.len);
    }

    pub fn setOf(self: *const Graph, a: Allocator, names: []const []const u8) Allocator.Error!Set {
        var s = try self.emptySet(a);
        for (names) |l| if (self.indexOf(l)) |i| s.set(i);
        return s;
    }

    pub fn labels(self: *const Graph, a: Allocator, s: Set) Allocator.Error![]const []const u8 {
        const out = try a.alloc([]const u8, s.count());
        var it = s.iterator(.{});
        var k: usize = 0;
        while (it.next()) |i| : (k += 1) out[k] = self.nodes[i].label;
        return out;
    }
};

fn nodeLessThan(_: void, x: Node, y: Node) bool {
    return std.mem.lessThan(u8, x.label, y.label);
}

fn dedupSorted(items: []Index) []Index {
    if (items.len == 0) return items;
    var w: usize = 1;
    for (items[1..]) |v| {
        if (v != items[w - 1]) {
            items[w] = v;
            w += 1;
        }
    }
    return items[0..w];
}

fn closure(
    a: Allocator,
    n: usize,
    adj: []const []const Index,
    from: Set,
    allowed: ?Set,
    max_depth: ?u32,
) Allocator.Error!Set {
    var seen = try Set.initEmpty(a, n);
    var frontier: std.ArrayList(Index) = .empty;
    defer frontier.deinit(a);
    var next: std.ArrayList(Index) = .empty;
    defer next.deinit(a);

    var it = from.iterator(.{});
    while (it.next()) |i| {
        if (allowed) |al| if (!al.isSet(i)) continue;
        seen.set(i);
        try frontier.append(a, @intCast(i));
    }
    var depth: u32 = 0;
    while (frontier.items.len > 0) : (depth += 1) {
        if (max_depth) |m| if (depth >= m) break;
        next.clearRetainingCapacity();
        for (frontier.items) |i| {
            for (adj[i]) |j| {
                if (seen.isSet(j)) continue;
                if (allowed) |al| if (!al.isSet(j)) continue;
                seen.set(j);
                try next.append(a, j);
            }
        }
        std.mem.swap(std.ArrayList(Index), &frontier, &next);
    }
    return seen;
}

pub fn deps(a: Allocator, g: *const Graph, x: Set, max_depth: ?u32) Allocator.Error!Set {
    return closure(a, g.nodes.len, g.fwd, x, null, max_depth);
}

pub fn rdeps(a: Allocator, g: *const Graph, universe: Set, x: Set, max_depth: ?u32) Allocator.Error!Set {
    var allowed = try deps(a, g, universe, null);
    defer allowed.deinit(a);
    return closure(a, g.nodes.len, g.rev, x, allowed, max_depth);
}

pub fn allpaths(a: Allocator, g: *const Graph, from: Set, to: Set) Allocator.Error!Set {
    var down = try deps(a, g, from, null);
    errdefer down.deinit(a);
    var up = try closure(a, g.nodes.len, g.rev, to, null, null);
    defer up.deinit(a);
    down.setIntersection(up);
    return down;
}

pub fn somepath(a: Allocator, g: *const Graph, from: Set, to: Set) Allocator.Error![]const Index {
    const n = g.nodes.len;
    const none = std.math.maxInt(Index);
    const parent = try a.alloc(Index, n);
    defer a.free(parent);
    @memset(parent, none);
    var seen = try Set.initEmpty(a, n);
    defer seen.deinit(a);
    var queue: std.ArrayList(Index) = .empty;
    defer queue.deinit(a);

    var it = from.iterator(.{});
    while (it.next()) |i| {
        seen.set(i);
        try queue.append(a, @intCast(i));
    }
    var head: usize = 0;
    const end: ?Index = found: while (head < queue.items.len) : (head += 1) {
        const i = queue.items[head];
        if (to.isSet(i)) break :found i;
        for (g.fwd[i]) |j| {
            if (seen.isSet(j)) continue;
            seen.set(j);
            parent[j] = i;
            try queue.append(a, j);
        }
    } else null;

    const last = end orelse return &.{};
    var len: usize = 1;
    var cur = last;
    while (parent[cur] != none) : (len += 1) cur = parent[cur];
    const path = try a.alloc(Index, len);
    cur = last;
    var k = len;
    while (true) {
        k -= 1;
        path[k] = cur;
        if (parent[cur] == none) break;
        cur = parent[cur];
    }
    return path;
}

pub fn owner(a: Allocator, g: *const Graph, files: []const []const u8) Allocator.Error!Set {
    var s = try g.emptySet(a);
    for (g.nodes, 0..) |node, i| {
        for (node.srcs) |src| {
            if (containsPath(files, node.package, src)) {
                s.set(i);
                break;
            }
        }
    }
    return s;
}

fn containsPath(files: []const []const u8, package: []const u8, src: []const u8) bool {
    for (files) |f| if (isPackageSrc(f, package, src)) return true;
    return false;
}

pub fn isPackageSrc(path: []const u8, package: []const u8, src: []const u8) bool {
    if (package.len == 0) return std.mem.eql(u8, path, src);
    return path.len == package.len + 1 + src.len and
        std.mem.startsWith(u8, path, package) and path[package.len] == '/' and
        std.mem.endsWith(u8, path, src);
}

pub fn filter(a: Allocator, g: *const Graph, s: Set, ctx: anytype, comptime keep: fn (@TypeOf(ctx), Node) bool) Allocator.Error!Set {
    var out = try g.emptySet(a);
    var it = s.iterator(.{});
    while (it.next()) |i| if (keep(ctx, g.nodes[i])) out.set(i);
    return out;
}

pub fn unionOf(a: Allocator, x: Set, y: Set) Allocator.Error!Set {
    var out = try x.clone(a);
    out.setUnion(y);
    return out;
}

pub fn intersect(a: Allocator, x: Set, y: Set) Allocator.Error!Set {
    var out = try x.clone(a);
    out.setIntersection(y);
    return out;
}

pub fn except(a: Allocator, x: Set, y: Set) Allocator.Error!Set {
    var out = try x.clone(a);
    var it = y.iterator(.{});
    while (it.next()) |i| out.unset(i);
    return out;
}

pub fn writeDot(g: *const Graph, s: Set, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("digraph sindri {\n");
    var it = s.iterator(.{});
    while (it.next()) |i| {
        try writer.writeAll("  ");
        try writeDotId(writer, g.nodes[i].label);
        try writer.writeAll(";\n");
    }
    it = s.iterator(.{});
    while (it.next()) |i| {
        for (g.fwd[i]) |j| {
            if (!s.isSet(j)) continue;
            try writer.writeAll("  ");
            try writeDotId(writer, g.nodes[i].label);
            try writer.writeAll(" -> ");
            try writeDotId(writer, g.nodes[j].label);
            try writer.writeAll(";\n");
        }
    }
    try writer.writeAll("}\n");
}

pub fn writeDotPath(g: *const Graph, path: []const Index, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("digraph sindri {\n");
    for (path) |i| {
        try writer.writeAll("  ");
        try writeDotId(writer, g.nodes[i].label);
        try writer.writeAll(";\n");
    }
    if (path.len > 1) for (path[0 .. path.len - 1], path[1..]) |i, j| {
        try writer.writeAll("  ");
        try writeDotId(writer, g.nodes[i].label);
        try writer.writeAll(" -> ");
        try writeDotId(writer, g.nodes[j].label);
        try writer.writeAll(";\n");
    };
    try writer.writeAll("}\n");
}

fn writeDotId(writer: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('"');
    for (s) |c| {
        if (c == '"' or c == '\\') try writer.writeByte('\\');
        try writer.writeByte(c);
    }
    try writer.writeByte('"');
}

const test_nodes = [_]Node{
    .{ .label = "//b:bin", .package = "b", .srcs = &.{"main.zig"}, .deps = &.{"//b:lib"} },
    .{ .label = "//a:bin", .package = "a", .srcs = &.{"main.zig"}, .deps = &.{ "//a:lib", "//a:lib" } },
    .{ .label = "//a:lib", .package = "a", .srcs = &.{ "lib.zig", "shared.zig" }, .deps = &.{ "//c:core", "//b:lib" } },
    .{ .label = "//b:lib", .package = "b", .srcs = &.{"lib.zig"}, .deps = &.{ "//c:core", "//external:gone" } },
    .{ .label = "//c:core", .package = "c", .srcs = &.{"core.zig"}, .deps = &.{"//d:util"} },
    .{ .label = "//d:util", .package = "d", .srcs = &.{"util.zig"} },
    .{ .label = "//e:island", .package = "", .srcs = &.{"island.zig"} },
};

const TestCtx = struct {
    arena: std.heap.ArenaAllocator,
    g: Graph,

    fn init() !TestCtx {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena.deinit();
        const g = try Graph.init(arena.allocator(), &test_nodes);
        return .{ .arena = arena, .g = g };
    }

    fn deinit(self: *TestCtx) void {
        self.arena.deinit();
    }

    fn a(self: *TestCtx) Allocator {
        return self.arena.allocator();
    }

    fn set(self: *TestCtx, ls: []const []const u8) !Set {
        return self.g.setOf(self.a(), ls);
    }

    fn expect(self: *TestCtx, expected: []const []const u8, s: Set) !void {
        const got = try self.g.labels(self.a(), s);
        try std.testing.expectEqual(expected.len, got.len);
        for (expected, got) |e, g| try std.testing.expectEqualStrings(e, g);
    }

    fn expectPath(self: *TestCtx, expected: []const []const u8, path: []const Index) !void {
        try std.testing.expectEqual(expected.len, path.len);
        for (expected, path) |e, i| try std.testing.expectEqualStrings(e, self.g.nodes[i].label);
    }
};

test "deps: transitive closure including the start set, limited by depth" {
    var t = try TestCtx.init();
    defer t.deinit();
    const x = try t.set(&.{"//a:bin"});
    try t.expect(&.{ "//a:bin", "//a:lib", "//b:lib", "//c:core", "//d:util" }, try deps(t.a(), &t.g, x, null));
    try t.expect(&.{"//a:bin"}, try deps(t.a(), &t.g, x, 0));
    try t.expect(&.{ "//a:bin", "//a:lib" }, try deps(t.a(), &t.g, x, 1));
    try t.expect(&.{ "//a:bin", "//a:lib", "//b:lib", "//c:core" }, try deps(t.a(), &t.g, x, 2));
}

test "rdeps: dependents within the universe's closure, limited by depth" {
    var t = try TestCtx.init();
    defer t.deinit();
    const all = try t.g.fullSet(t.a());
    const core = try t.set(&.{"//c:core"});
    try t.expect(&.{ "//a:bin", "//a:lib", "//b:bin", "//b:lib", "//c:core" }, try rdeps(t.a(), &t.g, all, core, null));
    try t.expect(&.{ "//a:lib", "//b:lib", "//c:core" }, try rdeps(t.a(), &t.g, all, core, 1));
    try t.expect(&.{ "//b:bin", "//b:lib", "//c:core" }, try rdeps(t.a(), &t.g, try t.set(&.{"//b:bin"}), core, null));
    try t.expect(&.{}, try rdeps(t.a(), &t.g, try t.set(&.{"//d:util"}), core, null));
}

test "allpaths: every target on a path between the two sets" {
    var t = try TestCtx.init();
    defer t.deinit();
    const from = try t.set(&.{"//a:bin"});
    try t.expect(&.{ "//a:bin", "//a:lib", "//b:lib", "//c:core" }, try allpaths(t.a(), &t.g, from, try t.set(&.{"//c:core"})));
    try t.expect(&.{}, try allpaths(t.a(), &t.g, from, try t.set(&.{"//e:island"})));
    try t.expect(&.{}, try allpaths(t.a(), &t.g, try t.set(&.{"//c:core"}), try t.set(&.{"//a:bin"})));
}

test "somepath: a shortest path, deterministic on ties, empty when unreachable" {
    var t = try TestCtx.init();
    defer t.deinit();
    const from = try t.set(&.{"//a:bin"});
    try t.expectPath(&.{ "//a:bin", "//a:lib", "//c:core", "//d:util" }, try somepath(t.a(), &t.g, from, try t.set(&.{"//d:util"})));
    try t.expectPath(&.{"//a:bin"}, try somepath(t.a(), &t.g, from, from));
    try t.expectPath(&.{ "//b:bin", "//b:lib" }, try somepath(t.a(), &t.g, try t.set(&.{ "//a:bin", "//b:bin" }), try t.set(&.{"//b:lib"})));
    try t.expectPath(&.{}, try somepath(t.a(), &t.g, try t.set(&.{"//d:util"}), try t.set(&.{"//a:bin"})));
}

test "owner: targets listing a workspace path in srcs, root package included" {
    var t = try TestCtx.init();
    defer t.deinit();
    try t.expect(&.{"//a:lib"}, try owner(t.a(), &t.g, &.{"a/shared.zig"}));
    try t.expect(&.{ "//a:bin", "//b:lib", "//e:island" }, try owner(t.a(), &t.g, &.{ "a/main.zig", "b/lib.zig", "island.zig" }));
    try t.expect(&.{}, try owner(t.a(), &t.g, &.{ "a/missing.zig", "ab/lib.zig", "lib.zig" }));
}

test "set operations and filters" {
    var t = try TestCtx.init();
    defer t.deinit();
    const x = try t.set(&.{ "//a:bin", "//a:lib", "//c:core" });
    const y = try t.set(&.{ "//a:lib", "//d:util" });
    try t.expect(&.{ "//a:bin", "//a:lib", "//c:core", "//d:util" }, try unionOf(t.a(), x, y));
    try t.expect(&.{"//a:lib"}, try intersect(t.a(), x, y));
    try t.expect(&.{ "//a:bin", "//c:core" }, try except(t.a(), x, y));
    const in_a = try filter(t.a(), &t.g, x, @as([]const u8, "a"), struct {
        fn keep(pkg: []const u8, n: Node) bool {
            return std.mem.eql(u8, n.package, pkg);
        }
    }.keep);
    try t.expect(&.{ "//a:bin", "//a:lib" }, in_a);
}

test "graph ignores deps outside it and duplicate nodes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const g = try Graph.init(arena.allocator(), &(test_nodes ++ [_]Node{test_nodes[0]}));
    try std.testing.expectEqual(@as(usize, 7), g.nodes.len);
    try std.testing.expectEqual(@as(usize, 1), g.fwd[g.indexOf("//a:bin").?].len);
    try std.testing.expectEqual(@as(usize, 1), g.fwd[g.indexOf("//b:lib").?].len);
}

test "writeDot: induced subgraph and path, sorted and quoted" {
    var t = try TestCtx.init();
    defer t.deinit();
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try writeDot(&t.g, try t.set(&.{ "//a:lib", "//b:lib", "//c:core" }), &buf.writer);
    try std.testing.expectEqualStrings(
        \\digraph sindri {
        \\  "//a:lib";
        \\  "//b:lib";
        \\  "//c:core";
        \\  "//a:lib" -> "//b:lib";
        \\  "//a:lib" -> "//c:core";
        \\  "//b:lib" -> "//c:core";
        \\}
        \\
    , buf.written());

    buf.clearRetainingCapacity();
    const path = try somepath(t.a(), &t.g, try t.set(&.{"//b:bin"}), try t.set(&.{"//c:core"}));
    try writeDotPath(&t.g, path, &buf.writer);
    try std.testing.expectEqualStrings(
        \\digraph sindri {
        \\  "//b:bin";
        \\  "//b:lib";
        \\  "//c:core";
        \\  "//b:bin" -> "//b:lib";
        \\  "//b:lib" -> "//c:core";
        \\}
        \\
    , buf.written());
}
