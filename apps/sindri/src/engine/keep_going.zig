const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const schedule_graph = @import("schedule_graph.zig");
const events = @import("events.zig");
const ir = @import("../ir/ir.zig");
const path_mod = @import("../loader/path.zig");

pub const RunFailure = struct {
    label: []const u8,
    exit_code: ?i32,
};

pub const Summary = struct {
    failed_actions: usize = 0,
    skipped_actions: usize = 0,
    failed_targets: []const []const u8 = &.{},
    skipped_targets: []const []const u8 = &.{},
    incompatible_actions: usize = 0,
    incompatible_targets: []const []const u8 = &.{},
    failed_runs: []const RunFailure = &.{},
    skipped_runs: []const []const u8 = &.{},
    incompatible_runs: []const []const u8 = &.{},

    pub fn failed(self: Summary) bool {
        return self.failed_actions > 0 or self.failed_runs.len > 0;
    }
};

pub const Targets = struct {
    failed: []const []const u8,
    skipped: []const []const u8,
    incompatible: []const []const u8,
};

pub fn failedTargets(
    arena: Allocator,
    nodes: []const schedule_graph.ScheduledAction,
    outcomes: []const events.Outcome,
) Allocator.Error!Targets {
    var failed: std.StringArrayHashMapUnmanaged(void) = .empty;
    var skipped: std.StringArrayHashMapUnmanaged(void) = .empty;
    var incompatible: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (nodes, outcomes) |node, outcome| {
        const target = events.actionTarget(node.id);
        switch (outcome) {
            .succeeded, .cached => {},
            .failed, .timed_out => {
                try failed.put(arena, target, {});
                _ = skipped.swapRemove(target);
                _ = incompatible.swapRemove(target);
            },
            .skipped => if (!failed.contains(target)) {
                try skipped.put(arena, target, {});
                _ = incompatible.swapRemove(target);
            },
            .incompatible => if (!failed.contains(target) and !skipped.contains(target)) try incompatible.put(arena, target, {}),
        }
    }
    return .{
        .failed = try sortedKeys(arena, &failed),
        .skipped = try sortedKeys(arena, &skipped),
        .incompatible = try sortedKeys(arena, &incompatible),
    };
}

fn sortedKeys(arena: Allocator, set: *const std.StringArrayHashMapUnmanaged(void)) Allocator.Error![]const []const u8 {
    const keys = try arena.dupe([]const u8, set.keys());
    std.mem.sort([]const u8, keys, {}, path_mod.lessThanStr);
    return keys;
}

pub fn writeSummary(w: *Io.Writer, s: Summary) Io.Writer.Error!void {
    try w.writeAll("--keep-going: ");
    var parts: usize = 0;
    if (s.failed_actions > 0 or s.skipped_actions > 0 or s.incompatible_actions > 0) {
        try w.print("{d} {s} failed", .{ s.failed_actions, plural(s.failed_actions, "action", "actions") });
        if (s.skipped_actions > 0) try w.print(", {d} skipped", .{s.skipped_actions});
        if (s.incompatible_actions > 0) try w.print(", {d} incompatible", .{s.incompatible_actions});
        parts += 1;
    }
    if (s.failed_runs.len > 0 or s.skipped_runs.len > 0 or s.incompatible_runs.len > 0) {
        if (parts > 0) try w.writeAll("; ");
        try w.print("{d} run {s} failed", .{ s.failed_runs.len, plural(s.failed_runs.len, "target", "targets") });
        if (s.skipped_runs.len > 0) try w.print(", {d} skipped", .{s.skipped_runs.len});
        if (s.incompatible_runs.len > 0) try w.print(", {d} incompatible", .{s.incompatible_runs.len});
    }
    try w.writeByte('\n');
    for (s.failed_targets) |t| try w.print("  build failed:  {s}\n", .{t});
    for (s.skipped_targets) |t| try w.print("  build skipped: {s} (a dependency failed)\n", .{t});
    for (s.incompatible_targets) |t| try w.print("  build incompatible: {s} (it or a dependency must run on the target platform)\n", .{t});
    for (s.failed_runs) |r| {
        if (r.exit_code) |code| {
            if (code < 0)
                try w.print("  run failed:    {s} (killed by signal {d})\n", .{ r.label, -code })
            else
                try w.print("  run failed:    {s} (exit code {d})\n", .{ r.label, code });
        } else try w.print("  run failed:    {s} (timed out)\n", .{r.label});
    }
    for (s.skipped_runs) |t| try w.print("  run skipped:   {s} (its build or a runnable dependency failed)\n", .{t});
    for (s.incompatible_runs) |t| try w.print("  run incompatible: {s} (it, its build or a runnable dependency is incompatible)\n", .{t});
}

fn plural(n: usize, one: []const u8, many: []const u8) []const u8 {
    return if (n == 1) one else many;
}

test "failedTargets lists a target once, as failed when any of its actions failed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const dummy: ir.Action = .{ .argv = &.{}, .env = &.{}, .input_depset = 0, .outputs = &.{}, .platform_properties = &.{} };
    const nodes = [_]schedule_graph.ScheduledAction{
        .{ .id = "//z:t#0", .action = dummy, .depends_on = &.{} },
        .{ .id = "//z:t#1", .action = dummy, .depends_on = &.{} },
        .{ .id = "//a:t#0", .action = dummy, .depends_on = &.{} },
        .{ .id = "//m:t#0", .action = dummy, .depends_on = &.{} },
        .{ .id = "//m:t#1", .action = dummy, .depends_on = &.{} },
        .{ .id = "//b:t#0", .action = dummy, .depends_on = &.{} },
    };
    const got = try failedTargets(arena.allocator(), &nodes, &.{ .skipped, .failed, .failed, .skipped, .skipped, .succeeded });
    try std.testing.expectEqual(@as(usize, 0), got.incompatible.len);
    try std.testing.expectEqual(@as(usize, 2), got.failed.len);
    try std.testing.expectEqualStrings("//a:t", got.failed[0]);
    try std.testing.expectEqualStrings("//z:t", got.failed[1]);
    try std.testing.expectEqual(@as(usize, 1), got.skipped.len);
    try std.testing.expectEqualStrings("//m:t", got.skipped[0]);
}

test "writeSummary counts failures and skips and lists each target" {
    var buf: Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try writeSummary(&buf.writer, .{
        .failed_actions = 2,
        .skipped_actions = 1,
        .failed_targets = &.{ "//a:bad", "//b:bad" },
        .skipped_targets = &.{"//c:top"},
        .failed_runs = &.{ .{ .label = "//r:x", .exit_code = 5 }, .{ .label = "//r:y", .exit_code = null } },
        .skipped_runs = &.{"//r:z"},
    });
    try std.testing.expectEqualStrings(
        \\--keep-going: 2 actions failed, 1 skipped; 2 run targets failed, 1 skipped
        \\  build failed:  //a:bad
        \\  build failed:  //b:bad
        \\  build skipped: //c:top (a dependency failed)
        \\  run failed:    //r:x (exit code 5)
        \\  run failed:    //r:y (timed out)
        \\  run skipped:   //r:z (its build or a runnable dependency failed)
        \\
    , buf.written());
}

test "failedTargets lists a target as incompatible only when none of its actions failed or was skipped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const dummy: ir.Action = .{ .argv = &.{}, .env = &.{}, .input_depset = 0, .outputs = &.{}, .platform_properties = &.{} };
    const nodes = [_]schedule_graph.ScheduledAction{
        .{ .id = "//n:t#0", .action = dummy, .depends_on = &.{} },
        .{ .id = "//m:t#0", .action = dummy, .depends_on = &.{} },
        .{ .id = "//m:t#1", .action = dummy, .depends_on = &.{} },
        .{ .id = "//f:t#0", .action = dummy, .depends_on = &.{} },
        .{ .id = "//f:t#1", .action = dummy, .depends_on = &.{} },
        .{ .id = "//a:t#0", .action = dummy, .depends_on = &.{} },
    };
    const got = try failedTargets(arena.allocator(), &nodes, &.{ .incompatible, .incompatible, .skipped, .incompatible, .failed, .incompatible });
    try std.testing.expectEqual(@as(usize, 1), got.failed.len);
    try std.testing.expectEqualStrings("//f:t", got.failed[0]);
    try std.testing.expectEqual(@as(usize, 1), got.skipped.len);
    try std.testing.expectEqualStrings("//m:t", got.skipped[0]);
    try std.testing.expectEqual(@as(usize, 2), got.incompatible.len);
    try std.testing.expectEqualStrings("//a:t", got.incompatible[0]);
    try std.testing.expectEqualStrings("//n:t", got.incompatible[1]);
}

test "writeSummary counts and lists incompatible builds and runs apart from skipped ones" {
    var buf: Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try writeSummary(&buf.writer, .{
        .failed_actions = 1,
        .incompatible_actions = 3,
        .failed_targets = &.{"//a:bad"},
        .incompatible_targets = &.{"//n:native"},
        .incompatible_runs = &.{"//n:smoke"},
    });
    try std.testing.expectEqualStrings(
        \\--keep-going: 1 action failed, 3 incompatible; 0 run targets failed, 1 incompatible
        \\  build failed:  //a:bad
        \\  build incompatible: //n:native (it or a dependency must run on the target platform)
        \\  run incompatible: //n:smoke (it, its build or a runnable dependency is incompatible)
        \\
    , buf.written());
}

test "writeSummary names the signal that killed a run target" {
    var buf: Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try writeSummary(&buf.writer, .{ .failed_runs = &.{.{ .label = "//r:k", .exit_code = -9 }} });
    try std.testing.expect(std.mem.find(u8, buf.written(), "  run failed:    //r:k (killed by signal 9)\n") != null);
}
