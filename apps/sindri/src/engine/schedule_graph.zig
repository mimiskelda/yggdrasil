const std = @import("std");
const Allocator = std.mem.Allocator;
const ir = @import("../ir/ir.zig");

pub const Action = ir.Action;

pub const ScheduledAction = struct {
    id: []const u8,
    action: Action,
    depends_on: []const usize,
    timeout_s: ?u64 = null,
    attempts: u32 = 1,
    step: bool = false,
    locks: []const []const u8 = &.{},
    alone: bool = false,
};

pub const no_action: Action = .{ .argv = &.{}, .env = &.{}, .input_depset = 0, .outputs = &.{}, .platform_properties = &.{} };

pub const FailedAttempt = struct {
    log_path: ?[]const u8,
};

pub const ReadyQueue = struct {
    items: []usize,
    head: usize = 0,
    tail: usize = 0,

    pub fn len(self: *const ReadyQueue) usize {
        return self.tail - self.head;
    }

    pub fn push(self: *ReadyQueue, idx: usize) void {
        self.items[self.tail] = idx;
        self.tail += 1;
    }

    pub fn pop(self: *ReadyQueue) usize {
        const idx = self.items[self.head];
        self.head += 1;
        return idx;
    }

    pub fn take(self: *ReadyQueue, at: usize) usize {
        const idx = self.items[at];
        var k = at;
        while (k > self.head) : (k -= 1) self.items[k] = self.items[k - 1];
        self.head += 1;
        return idx;
    }
};

pub const Locks = struct {
    flat: []usize,
    ids: [][]const usize,
    held: []bool,

    pub fn init(allocator: Allocator, nodes: []const ScheduledAction) !Locks {
        var names: std.StringHashMapUnmanaged(usize) = .empty;
        defer names.deinit(allocator);
        var total: usize = 0;
        for (nodes) |node| total += node.locks.len;
        const flat = try allocator.alloc(usize, total);
        errdefer allocator.free(flat);
        const ids = try allocator.alloc([]const usize, nodes.len);
        errdefer allocator.free(ids);
        var at: usize = 0;
        for (nodes, ids) |node, *dst| {
            for (node.locks, flat[at..][0..node.locks.len]) |name, *id| {
                const gop = try names.getOrPut(allocator, name);
                if (!gop.found_existing) gop.value_ptr.* = names.count() - 1;
                id.* = gop.value_ptr.*;
            }
            dst.* = flat[at..][0..node.locks.len];
            at += node.locks.len;
        }
        const held = try allocator.alloc(bool, names.count());
        @memset(held, false);
        return .{ .flat = flat, .ids = ids, .held = held };
    }

    pub fn deinit(self: *Locks, allocator: Allocator) void {
        allocator.free(self.held);
        allocator.free(self.ids);
        allocator.free(self.flat);
    }

    pub fn free(self: *const Locks, idx: usize) bool {
        for (self.ids[idx]) |id| if (self.held[id]) return false;
        return true;
    }

    pub fn set(self: *Locks, idx: usize, value: bool) void {
        for (self.ids[idx]) |id| self.held[id] = value;
    }
};

pub const Graph = struct {
    offsets: []usize,
    edges: []usize,
    in_degree: []usize,

    pub fn init(allocator: Allocator, nodes: []const ScheduledAction) !Graph {
        const n = nodes.len;
        const in_degree = try allocator.alloc(usize, n);
        errdefer allocator.free(in_degree);
        @memset(in_degree, 0);
        const offsets = try allocator.alloc(usize, n + 1);
        errdefer allocator.free(offsets);
        @memset(offsets, 0);

        for (nodes, 0..) |node, idx| {
            for (node.depends_on) |dep| {
                if (dep >= n or dep == idx) return error.InvalidDependencyIndex;
                in_degree[idx] += 1;
                offsets[dep + 1] += 1;
            }
        }
        for (1..n + 1) |i| offsets[i] += offsets[i - 1];

        const edges = try allocator.alloc(usize, offsets[n]);
        for (nodes, 0..) |node, idx| {
            for (node.depends_on) |dep| {
                edges[offsets[dep]] = idx;
                offsets[dep] += 1;
            }
        }
        var i = n;
        while (i > 0) : (i -= 1) offsets[i] = offsets[i - 1];
        offsets[0] = 0;

        return .{ .offsets = offsets, .edges = edges, .in_degree = in_degree };
    }

    pub fn deinit(self: *Graph, allocator: Allocator) void {
        allocator.free(self.offsets);
        allocator.free(self.edges);
        allocator.free(self.in_degree);
    }

    pub fn dependents(self: *const Graph, idx: usize) []const usize {
        return self.edges[self.offsets[idx]..self.offsets[idx + 1]];
    }

    pub fn checkAcyclic(self: *const Graph, allocator: Allocator) !void {
        const in_degree = try allocator.dupe(usize, self.in_degree);
        defer allocator.free(in_degree);
        var queue: ReadyQueue = .{ .items = try allocator.alloc(usize, in_degree.len) };
        defer allocator.free(queue.items);
        for (in_degree, 0..) |deg, idx| {
            if (deg == 0) queue.push(idx);
        }
        while (queue.len() > 0) {
            for (self.dependents(queue.pop())) |child| {
                in_degree[child] -= 1;
                if (in_degree[child] == 0) queue.push(child);
            }
        }
        if (queue.tail != in_degree.len) return error.ActionCycle;
    }
};

pub fn takeReady(ready: *ReadyQueue, nodes: []const ScheduledAction, locks: *const Locks, in_flight: usize, max_jobs: usize, alone: bool) ?usize {
    if (in_flight >= max_jobs or alone) return null;
    var at = ready.head;
    while (at < ready.tail) : (at += 1) {
        const idx = ready.items[at];
        if (nodes[idx].alone and in_flight > 0) continue;
        if (!locks.free(idx)) continue;
        return ready.take(at);
    }
    return null;
}

test "the scheduler graph lists each action's dependents in action order and rejects cycles and invalid indexes" {
    const gpa = std.testing.allocator;
    const dummy: Action = .{
        .argv = &.{"/bin/true"},
        .env = &.{},
        .input_depset = 0,
        .outputs = &.{},
        .platform_properties = &.{},
    };
    const dag = [_]ScheduledAction{
        .{ .id = "a", .action = dummy, .depends_on = &.{} },
        .{ .id = "b", .action = dummy, .depends_on = &.{} },
        .{ .id = "c", .action = dummy, .depends_on = &.{ 1, 0 } },
        .{ .id = "d", .action = dummy, .depends_on = &.{} },
        .{ .id = "e", .action = dummy, .depends_on = &.{ 0, 2 } },
        .{ .id = "f", .action = dummy, .depends_on = &.{0} },
    };
    var graph = try Graph.init(gpa, &dag);
    defer graph.deinit(gpa);
    try graph.checkAcyclic(gpa);
    try std.testing.expectEqualSlices(usize, &.{ 2, 4, 5 }, graph.dependents(0));
    try std.testing.expectEqualSlices(usize, &.{2}, graph.dependents(1));
    try std.testing.expectEqualSlices(usize, &.{4}, graph.dependents(2));
    try std.testing.expectEqualSlices(usize, &.{}, graph.dependents(3));
    try std.testing.expectEqualSlices(usize, &.{}, graph.dependents(5));
    try std.testing.expectEqualSlices(usize, &.{ 0, 0, 2, 0, 2, 1 }, graph.in_degree);

    const cyclic = [_]ScheduledAction{
        .{ .id = "a", .action = dummy, .depends_on = &.{} },
        .{ .id = "b", .action = dummy, .depends_on = &.{ 0, 2 } },
        .{ .id = "c", .action = dummy, .depends_on = &.{1} },
    };
    var cyclic_graph = try Graph.init(gpa, &cyclic);
    defer cyclic_graph.deinit(gpa);
    try std.testing.expectError(error.ActionCycle, cyclic_graph.checkAcyclic(gpa));

    const self_loop = [_]ScheduledAction{.{ .id = "a", .action = dummy, .depends_on = &.{0} }};
    try std.testing.expectError(error.InvalidDependencyIndex, Graph.init(gpa, &self_loop));
    const out_of_range = [_]ScheduledAction{.{ .id = "a", .action = dummy, .depends_on = &.{1} }};
    try std.testing.expectError(error.InvalidDependencyIndex, Graph.init(gpa, &out_of_range));
}

test "ready selection skips a node whose lock is held, holds an alone node while others run, and stops at max_jobs" {
    const gpa = std.testing.allocator;
    const nodes = [_]ScheduledAction{
        .{ .id = "a", .action = no_action, .depends_on = &.{}, .locks = &.{"db"} },
        .{ .id = "b", .action = no_action, .depends_on = &.{}, .locks = &.{"db"} },
        .{ .id = "c", .action = no_action, .depends_on = &.{}, .alone = true },
        .{ .id = "d", .action = no_action, .depends_on = &.{} },
    };
    var locks = try Locks.init(gpa, &nodes);
    defer locks.deinit(gpa);
    var items: [nodes.len]usize = undefined;
    var ready: ReadyQueue = .{ .items = &items };
    for (0..nodes.len) |idx| ready.push(idx);

    try std.testing.expectEqual(@as(?usize, 0), takeReady(&ready, &nodes, &locks, 0, 4, false));
    locks.set(0, true);
    try std.testing.expectEqual(@as(?usize, 3), takeReady(&ready, &nodes, &locks, 1, 4, false));
    try std.testing.expectEqual(@as(?usize, null), takeReady(&ready, &nodes, &locks, 2, 4, false));
    try std.testing.expectEqual(@as(?usize, null), takeReady(&ready, &nodes, &locks, 2, 2, false));
    locks.set(0, false);
    try std.testing.expectEqual(@as(?usize, null), takeReady(&ready, &nodes, &locks, 1, 1, false));
    try std.testing.expectEqual(@as(?usize, 1), takeReady(&ready, &nodes, &locks, 1, 4, false));
    try std.testing.expectEqual(@as(?usize, null), takeReady(&ready, &nodes, &locks, 1, 4, false));
    try std.testing.expectEqual(@as(?usize, null), takeReady(&ready, &nodes, &locks, 0, 4, true));
    try std.testing.expectEqual(@as(?usize, 2), takeReady(&ready, &nodes, &locks, 0, 4, false));
    try std.testing.expectEqual(@as(usize, 0), ready.len());
}
