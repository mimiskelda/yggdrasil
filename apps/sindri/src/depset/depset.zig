const std = @import("std");
const Allocator = std.mem.Allocator;

pub const ArtifactId = u64;
pub const DepsetId = u64;

pub const DepsetError = error{
    InvalidDepsetId,
} || Allocator.Error;

pub const TraversalOrder = enum {
    postorder,
    preorder,
};

pub const DepsetNode = struct {
    direct: []const ArtifactId,
    transitive: []const DepsetId,
};

const bitset_limit: u64 = 1 << 18;

const VisitedSet = union(enum) {
    bits: std.DynamicBitSetUnmanaged,
    map: std.AutoHashMapUnmanaged(u64, void),

    fn init(allocator: Allocator, bound: u64) Allocator.Error!VisitedSet {
        if (bound <= bitset_limit) {
            return .{ .bits = try std.DynamicBitSetUnmanaged.initEmpty(allocator, @intCast(bound)) };
        }
        return .{ .map = .empty };
    }

    fn deinit(self: *VisitedSet, allocator: Allocator) void {
        switch (self.*) {
            .bits => |*b| b.deinit(allocator),
            .map => |*m| m.deinit(allocator),
        }
    }

    fn contains(self: *const VisitedSet, id: u64) bool {
        return switch (self.*) {
            .bits => |b| b.isSet(@intCast(id)),
            .map => |m| m.contains(id),
        };
    }

    fn insert(self: *VisitedSet, allocator: Allocator, id: u64) Allocator.Error!bool {
        switch (self.*) {
            .bits => |*b| {
                if (b.isSet(@intCast(id))) return false;
                b.set(@intCast(id));
                return true;
            },
            .map => |*m| return !(try m.getOrPut(allocator, id)).found_existing,
        }
    }
};

pub const DepsetStore = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    nodes: std.ArrayList(DepsetNode),
    artifact_bound: u64 = 0,

    pub fn init(gpa: Allocator) DepsetStore {
        return .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .nodes = .empty,
        };
    }

    pub fn deinit(self: *DepsetStore) void {
        self.nodes.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn count(self: *const DepsetStore) usize {
        return self.nodes.items.len;
    }

    pub fn create(
        self: *DepsetStore,
        direct: []const ArtifactId,
        transitive: []const DepsetId,
    ) DepsetError!DepsetId {
        const current_len = self.nodes.items.len;
        for (transitive) |tid| {
            if (tid >= current_len) return error.InvalidDepsetId;
        }

        const a = self.arena.allocator();
        const direct_copy = if (direct.len == 0)
            &[_]ArtifactId{}
        else
            try a.dupe(ArtifactId, direct);
        const transitive_copy = if (transitive.len == 0)
            &[_]DepsetId{}
        else
            try a.dupe(DepsetId, transitive);

        for (direct) |art| {
            if (art >= self.artifact_bound) self.artifact_bound = art +| 1;
        }

        const id: DepsetId = @intCast(current_len);
        try self.nodes.append(self.gpa, .{
            .direct = direct_copy,
            .transitive = transitive_copy,
        });
        return id;
    }

    pub fn get(self: *const DepsetStore, id: DepsetId) error{InvalidDepsetId}!DepsetNode {
        if (id >= self.nodes.items.len) return error.InvalidDepsetId;
        return self.nodes.items[@intCast(id)];
    }

    pub fn flatten(
        self: *const DepsetStore,
        allocator: Allocator,
        id: DepsetId,
        order: TraversalOrder,
    ) DepsetError![]ArtifactId {
        if (id >= self.nodes.items.len) return error.InvalidDepsetId;

        var visited_depsets = try VisitedSet.init(allocator, id + 1);
        defer visited_depsets.deinit(allocator);

        var visited_artifacts = try VisitedSet.init(allocator, self.artifact_bound);
        defer visited_artifacts.deinit(allocator);

        var result: std.ArrayList(ArtifactId) = .empty;
        errdefer result.deinit(allocator);

        switch (order) {
            .preorder => {
                var stack: std.ArrayList(DepsetId) = .empty;
                defer stack.deinit(allocator);

                try stack.append(allocator, id);
                while (stack.pop()) |cur_id| {
                    if (!try visited_depsets.insert(allocator, cur_id)) continue;

                    const node = self.nodes.items[@intCast(cur_id)];
                    for (node.direct) |art| {
                        if (try visited_artifacts.insert(allocator, art)) {
                            try result.append(allocator, art);
                        }
                    }

                    var i: usize = node.transitive.len;
                    while (i > 0) {
                        i -= 1;
                        const child = node.transitive[i];
                        if (!visited_depsets.contains(child)) {
                            try stack.append(allocator, child);
                        }
                    }
                }
            },
            .postorder => {
                const Frame = struct {
                    id: DepsetId,
                    expanded: bool,
                };
                var stack: std.ArrayList(Frame) = .empty;
                defer stack.deinit(allocator);

                try stack.append(allocator, .{ .id = id, .expanded = false });
                while (stack.pop()) |frame| {
                    const node = self.nodes.items[@intCast(frame.id)];
                    if (frame.expanded) {
                        for (node.direct) |art| {
                            if (try visited_artifacts.insert(allocator, art)) {
                                try result.append(allocator, art);
                            }
                        }
                    } else {
                        if (!try visited_depsets.insert(allocator, frame.id)) continue;

                        try stack.append(allocator, .{ .id = frame.id, .expanded = true });
                        var i: usize = node.transitive.len;
                        while (i > 0) {
                            i -= 1;
                            const child = node.transitive[i];
                            if (!visited_depsets.contains(child)) {
                                try stack.append(allocator, .{ .id = child, .expanded = false });
                            }
                        }
                    }
                }
            },
        }

        return try result.toOwnedSlice(allocator);
    }
};

test "DepsetStore postorder and preorder deduplicated traversal" {
    const gpa = std.testing.allocator;
    var store = DepsetStore.init(gpa);
    defer store.deinit();

    const a = try store.create(&.{ 10, 11 }, &.{});
    const b = try store.create(&.{20}, &.{a});
    const c = try store.create(&.{ 30, 20 }, &.{a});
    const d = try store.create(&.{ 40, 10 }, &.{ b, c });

    const post = try store.flatten(gpa, d, .postorder);
    defer gpa.free(post);
    try std.testing.expectEqualSlices(ArtifactId, &.{ 10, 11, 20, 30, 40 }, post);

    const pre = try store.flatten(gpa, d, .preorder);
    defer gpa.free(pre);
    try std.testing.expectEqualSlices(ArtifactId, &.{ 40, 10, 20, 11, 30 }, pre);

    try std.testing.expectError(error.InvalidDepsetId, store.create(&.{1}, &.{999}));
    try std.testing.expectError(error.InvalidDepsetId, store.flatten(gpa, 999, .postorder));
}

test "DepsetStore flattens the same before and after an artifact id past the bitset limit" {
    const gpa = std.testing.allocator;
    var store = DepsetStore.init(gpa);
    defer store.deinit();

    const empty = try store.create(&.{}, &.{});
    const a = try store.create(&.{ 7, 3, 7 }, &.{empty});
    const b = try store.create(&.{ 100000, 3 }, &.{a});
    const c = try store.create(&.{ 3, 9 }, &.{ b, a });

    const expected = [_]struct { id: DepsetId, post: []const ArtifactId, pre: []const ArtifactId }{
        .{ .id = empty, .post = &.{}, .pre = &.{} },
        .{ .id = a, .post = &.{ 7, 3 }, .pre = &.{ 7, 3 } },
        .{ .id = b, .post = &.{ 7, 3, 100000 }, .pre = &.{ 100000, 3, 7 } },
        .{ .id = c, .post = &.{ 7, 3, 100000, 9 }, .pre = &.{ 3, 9, 100000, 7 } },
    };

    for (0..2) |round| {
        if (round == 1) {
            const d = try store.create(&.{ 5000000, 9 }, &.{c});
            const flat_d = try store.flatten(gpa, d, .postorder);
            defer gpa.free(flat_d);
            try std.testing.expectEqualSlices(ArtifactId, &.{ 7, 3, 100000, 9, 5000000 }, flat_d);
        }
        for (expected) |e| {
            const post = try store.flatten(gpa, e.id, .postorder);
            defer gpa.free(post);
            try std.testing.expectEqualSlices(ArtifactId, e.post, post);

            const pre = try store.flatten(gpa, e.id, .preorder);
            defer gpa.free(pre);
            try std.testing.expectEqualSlices(ArtifactId, e.pre, pre);
        }
    }
}

test "DepsetStore flattens artifact ids at the bitset limit and up to the largest u64" {
    const gpa = std.testing.allocator;
    var store = DepsetStore.init(gpa);
    defer store.deinit();

    const max = std.math.maxInt(ArtifactId);
    const below = try store.create(&.{ bitset_limit - 1, 1, bitset_limit - 1 }, &.{});
    const at = try store.create(&.{ bitset_limit, 1 }, &.{below});
    const top = try store.create(&.{ max, max - 1, max }, &.{ at, below });

    const post = try store.flatten(gpa, top, .postorder);
    defer gpa.free(post);
    try std.testing.expectEqualSlices(ArtifactId, &.{ bitset_limit - 1, 1, bitset_limit, max, max - 1 }, post);

    const pre = try store.flatten(gpa, top, .preorder);
    defer gpa.free(pre);
    try std.testing.expectEqualSlices(ArtifactId, &.{ max, max - 1, bitset_limit, 1, bitset_limit - 1 }, pre);
}

test "DepsetStore flattens a diamond whose depset ids are past the bitset limit" {
    const gpa = std.testing.allocator;
    var store = DepsetStore.init(gpa);
    defer store.deinit();

    for (0..bitset_limit) |_| _ = try store.create(&.{}, &.{});
    const shared = try store.create(&.{ 1, 2 }, &.{});
    const left = try store.create(&.{3}, &.{shared});
    const right = try store.create(&.{ 4, 1 }, &.{shared});
    const top = try store.create(&.{5}, &.{ left, right, shared });

    const post = try store.flatten(gpa, top, .postorder);
    defer gpa.free(post);
    try std.testing.expectEqualSlices(ArtifactId, &.{ 1, 2, 3, 4, 5 }, post);

    const pre = try store.flatten(gpa, top, .preorder);
    defer gpa.free(pre);
    try std.testing.expectEqualSlices(ArtifactId, &.{ 5, 3, 1, 2, 4 }, pre);
}

test "DepsetStore 1000-node diamond DAG O(1) creation and deterministic flattening" {
    const gpa = std.testing.allocator;
    var store = DepsetStore.init(gpa);
    defer store.deinit();

    const levels: usize = 500;
    const total_nodes = levels * 2;

    var prev_left = try store.create(&.{0}, &.{});
    var prev_right = try store.create(&.{1}, &.{});

    var level: usize = 1;
    while (level < levels) : (level += 1) {
        const left_art: ArtifactId = @intCast(level * 2);
        const right_art: ArtifactId = @intCast(level * 2 + 1);
        const cur_left = try store.create(&.{left_art}, &.{ prev_left, prev_right });
        const cur_right = try store.create(&.{right_art}, &.{ prev_left, prev_right });
        prev_left = cur_left;
        prev_right = cur_right;
    }

    try std.testing.expectEqual(total_nodes, store.count());
    const root = try store.create(&.{total_nodes}, &.{ prev_left, prev_right });
    try std.testing.expectEqual(total_nodes + 1, store.count());

    const flat1 = try store.flatten(gpa, root, .postorder);
    defer gpa.free(flat1);
    const flat2 = try store.flatten(gpa, root, .postorder);
    defer gpa.free(flat2);

    try std.testing.expectEqual(total_nodes + 1, flat1.len);
    try std.testing.expectEqualSlices(ArtifactId, flat1, flat2);

    try std.testing.expectEqual(@as(ArtifactId, 0), flat1[0]);
    try std.testing.expectEqual(@as(ArtifactId, 1), flat1[1]);
    try std.testing.expectEqual(@as(ArtifactId, total_nodes), flat1[flat1.len - 1]);

    const pre = try store.flatten(gpa, root, .preorder);
    defer gpa.free(pre);
    try std.testing.expectEqual(total_nodes + 1, pre.len);
    try std.testing.expectEqual(@as(ArtifactId, total_nodes), pre[0]);
}
