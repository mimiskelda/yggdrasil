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

pub const DepsetStore = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    nodes: std.ArrayList(DepsetNode),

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

        var visited_depsets = std.AutoHashMapUnmanaged(DepsetId, void).empty;
        defer visited_depsets.deinit(allocator);

        var visited_artifacts = std.AutoHashMapUnmanaged(ArtifactId, void).empty;
        defer visited_artifacts.deinit(allocator);

        var result: std.ArrayList(ArtifactId) = .empty;
        errdefer result.deinit(allocator);

        switch (order) {
            .preorder => {
                var stack: std.ArrayList(DepsetId) = .empty;
                defer stack.deinit(allocator);

                try stack.append(allocator, id);
                while (stack.pop()) |cur_id| {
                    const gop = try visited_depsets.getOrPut(allocator, cur_id);
                    if (gop.found_existing) continue;

                    const node = self.nodes.items[@intCast(cur_id)];
                    for (node.direct) |art| {
                        const agop = try visited_artifacts.getOrPut(allocator, art);
                        if (!agop.found_existing) {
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
                            const agop = try visited_artifacts.getOrPut(allocator, art);
                            if (!agop.found_existing) {
                                try result.append(allocator, art);
                            }
                        }
                    } else {
                        const gop = try visited_depsets.getOrPut(allocator, frame.id);
                        if (gop.found_existing) continue;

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
