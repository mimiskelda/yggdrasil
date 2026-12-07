const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ir = @import("ir.zig");
const scheduler = @import("scheduler.zig");
const Stream = @import("captured_stream.zig").Stream;

pub const Status = enum {
    passed,
    flaky,
    failed,
    timed_out,
    skipped,
    incompatible,

    fn heading(s: Status) []const u8 {
        return switch (s) {
            .passed => "PASSED",
            .flaky => "FLAKY",
            .failed => "FAILED",
            .timed_out => "TIMED OUT",
            .skipped => "SKIPPED",
            .incompatible => "INCOMPATIBLE",
        };
    }
};

pub const Result = struct {
    label: []const u8,
    status: Status,
    cached: bool = false,
    ran: bool = false,
    exit_code: ?i32 = null,
    output: Output = .none,
    failed_attempts: []const Attempt = &.{},

    pub fn ok(self: Result) bool {
        return self.status == .passed or self.status == .flaky;
    }

    pub fn fails(self: Result) bool {
        return !self.ok() and self.status != .incompatible;
    }
};

pub const Output = union(enum) {
    bytes: []const u8,
    captured: [2]Stream,
    saved: Saved,

    pub const Saved = struct {
        path: []const u8,
        len: u64,
    };

    pub const none: Output = .{ .bytes = "" };

    pub fn len(o: Output) u64 {
        return switch (o) {
            .bytes => |b| b.len,
            .captured => |s| s[0].len() + s[1].len(),
            .saved => |s| s.len,
        };
    }
};

pub const Attempt = struct {
    id: []const u8,
    number: u32,
    timed_out: bool,
    log_path: ?[]const u8,
};

pub const Blocked = enum {
    no,
    failed,
    incompatible,
};

pub const BuildState = struct {
    actions: usize = 0,
    cached: usize = 0,
    failed: bool = false,
    timed_out: bool = false,
    skipped: bool = false,
    incompatible: bool = false,
    failed_attempts: []const Attempt = &.{},

    pub fn allCached(self: BuildState) bool {
        return self.actions > 0 and self.cached == self.actions;
    }

    pub fn status(self: BuildState, deps: Blocked) ?Status {
        if (self.failed) return .failed;
        if (self.timed_out) return .timed_out;
        if (self.skipped or deps == .failed) return .skipped;
        if (self.incompatible or deps == .incompatible) return .incompatible;
        return null;
    }
};

pub fn buildStates(
    arena: Allocator,
    nodes: []const scheduler.ScheduledAction,
    outcomes: []const scheduler.Outcome,
    failed_attempts: []const []const scheduler.FailedAttempt,
) Allocator.Error!std.StringHashMapUnmanaged(BuildState) {
    var states: std.StringHashMapUnmanaged(BuildState) = .empty;
    for (nodes, outcomes, failed_attempts) |node, outcome, tries| {
        const gop = try states.getOrPut(arena, scheduler.actionTarget(node.id));
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const s = gop.value_ptr;
        s.actions += 1;
        switch (outcome) {
            .succeeded => {},
            .cached => s.cached += 1,
            .failed => s.failed = true,
            .timed_out => s.timed_out = true,
            .skipped => s.skipped = true,
            .incompatible => s.incompatible = true,
        }
        if (tries.len == 0) continue;
        const all = try arena.alloc(Attempt, s.failed_attempts.len + tries.len);
        @memcpy(all[0..s.failed_attempts.len], s.failed_attempts);
        for (tries, all[s.failed_attempts.len..]) |t, *dst| dst.* = .{
            .id = node.id,
            .number = t.number,
            .timed_out = t.timed_out,
            .log_path = if (t.log_path) |p| try arena.dupe(u8, p) else null,
        };
        s.failed_attempts = all;
    }
    return states;
}

pub fn cone(
    arena: Allocator,
    roots: []const []const u8,
    deps: *const std.StringHashMapUnmanaged([]const []const u8),
) Allocator.Error!std.StringHashMapUnmanaged(void) {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var stack: std.ArrayList([]const u8) = .empty;
    try stack.appendSlice(arena, roots);
    while (stack.pop()) |label| {
        if ((try seen.getOrPut(arena, label)).found_existing) continue;
        if (deps.get(label)) |ds| try stack.appendSlice(arena, ds);
    }
    return seen;
}

pub fn prune(
    arena: Allocator,
    nodes: []const scheduler.ScheduledAction,
    keep: *const std.StringHashMapUnmanaged(void),
) Allocator.Error![]scheduler.ScheduledAction {
    const new_index = try arena.alloc(?usize, nodes.len);
    var out: std.ArrayList(scheduler.ScheduledAction) = .empty;
    for (nodes, new_index) |node, *ni| {
        ni.* = if (keep.contains(scheduler.actionTarget(node.id))) out.items.len else null;
        if (ni.* != null) try out.append(arena, node);
    }
    for (out.items) |*node| {
        const deps = try arena.alloc(usize, node.depends_on.len);
        for (node.depends_on, deps) |d, *nd| nd.* = new_index[d].?;
        node.depends_on = deps;
    }
    return out.items;
}

pub fn writeFailureLogs(io: Io, w: *Io.Writer, tests: []const Result, dependencies: []const Result) Io.Writer.Error!void {
    for (tests) |r| {
        if (r.status != .failed and r.status != .timed_out) continue;
        if (!r.ran) continue;
        try w.print("error: test {s} ", .{r.label});
        try writeEnd(w, r);
        try writeOutput(io, w, r.output);
    }
    for (dependencies) |r| {
        try w.print("error: run target {s}, which tests depend on, ", .{r.label});
        try writeEnd(w, r);
        try writeOutput(io, w, r.output);
    }
    for (tests) |r| {
        if (r.status != .flaky) continue;
        try w.print("warning: test {s} is flaky: it passed after {d} failed {s}", .{
            r.label,
            r.failed_attempts.len,
            if (r.failed_attempts.len == 1) "attempt" else "attempts",
        });
        try w.writeAll(if (hasLogs(r.failed_attempts)) "; their logs:\n" else "\n");
        for (r.failed_attempts) |t| if (t.log_path) |p| try w.print("  {s}\n", .{p});
    }
}

fn hasLogs(attempts: []const Attempt) bool {
    for (attempts) |t| if (t.log_path != null) return true;
    return false;
}

pub fn writeRunAttemptLog(io: Io, w: *Io.Writer, r: Result, number: u32) Io.Writer.Error!void {
    try w.print("test {s} attempt {d} ", .{ r.label, number });
    try writeEnd(w, r);
    try writeOutput(io, w, r.output);
}

pub fn writeRawOutput(io: Io, w: *Io.Writer, output: Output) Io.Writer.Error!void {
    var sink: Sink = .{ .w = w };
    try writeChunks(io, &sink, output);
}

fn writeEnd(w: *Io.Writer, r: Result) Io.Writer.Error!void {
    if (r.exit_code) |code|
        try w.print("failed (exit code {d})", .{code})
    else
        try w.writeAll("timed out and was killed");
    try w.writeAll(if (r.output.len() > 0) "; its output:\n" else " with no output\n");
}

fn writeOutput(io: Io, w: *Io.Writer, output: Output) Io.Writer.Error!void {
    if (output.len() == 0) return;
    var sink: Sink = .{ .w = w };
    try writeChunks(io, &sink, output);
    if (sink.last != '\n') try w.writeByte('\n');
}

fn writeChunks(io: Io, sink: *Sink, output: Output) Io.Writer.Error!void {
    switch (output) {
        .bytes => |b| try sink.write(b),
        .captured => |streams| for (streams) |s| s.forEachChunk(io, sink) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            else => return sink.unreadable("captured output", err),
        },
        .saved => |saved| readSaved(io, sink, saved) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            else => return sink.unreadable(saved.path, err),
        },
    }
}

fn readSaved(io: Io, sink: *Sink, saved: Output.Saved) !void {
    const file = try Io.Dir.openFileAbsolute(io, saved.path, .{});
    defer file.close(io);
    var buf: [16 * 1024]u8 = undefined;
    var off: u64 = 0;
    while (off < saved.len) {
        const want: usize = @intCast(@min(buf.len, saved.len - off));
        const n = try file.readPositional(io, &.{buf[0..want]}, off);
        if (n == 0) return error.EndOfStream;
        try sink.write(buf[0..n]);
        off += n;
    }
}

const Sink = struct {
    w: *Io.Writer,
    last: u8 = '\n',

    pub fn write(self: *Sink, chunk: []const u8) Io.Writer.Error!void {
        if (chunk.len == 0) return;
        try self.w.writeAll(chunk);
        self.last = chunk[chunk.len - 1];
    }

    fn unreadable(self: *Sink, what: []const u8, err: anyerror) Io.Writer.Error!void {
        if (self.last != '\n') try self.w.writeByte('\n');
        try self.w.print("(the rest of its output cannot be read from {s}: {s})\n", .{ what, @errorName(err) });
        self.last = '\n';
    }
};

pub fn writeSummary(w: *Io.Writer, results: []const Result) Io.Writer.Error!void {
    var width: usize = 0;
    for (results) |r| width = @max(width, r.label.len);
    var counts = std.EnumArray(Status, usize).initFill(0);
    var cached: usize = 0;
    for (results) |r| {
        counts.getPtr(r.status).* += 1;
        if (r.cached) cached += 1;
        try w.print("{s}", .{r.label});
        try w.splatByteAll(' ', width - r.label.len + 2);
        try w.writeAll(r.status.heading());
        if (r.cached) try w.writeAll(" (cached)");
        if (r.status == .failed) if (r.exit_code) |code| try w.print(" (exit code {d})", .{code});
        if (r.status == .flaky) try w.print(" ({d} failed {s})", .{ r.failed_attempts.len, if (r.failed_attempts.len == 1) "attempt" else "attempts" });
        if (r.status == .skipped) try w.writeAll(" (a dependency failed)");
        if (r.status == .incompatible) try w.writeAll(" (needs the target platform)");
        try w.writeByte('\n');
    }
    try w.print("{d} {s}: {d} passed", .{ results.len, if (results.len == 1) "test" else "tests", counts.get(.passed) });
    if (cached > 0) try w.print(" ({d} cached)", .{cached});
    if (counts.get(.flaky) > 0) try w.print(", {d} flaky", .{counts.get(.flaky)});
    if (counts.get(.failed) > 0) try w.print(", {d} failed", .{counts.get(.failed)});
    if (counts.get(.timed_out) > 0) try w.print(", {d} timed out", .{counts.get(.timed_out)});
    if (counts.get(.skipped) > 0) try w.print(", {d} skipped", .{counts.get(.skipped)});
    if (counts.get(.incompatible) > 0) try w.print(", {d} incompatible", .{counts.get(.incompatible)});
    try w.writeByte('\n');
}

test "writeSummary lists each test with its status and counts the totals" {
    var buf: Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try writeSummary(&buf.writer, &.{
        .{ .label = "//a:test", .status = .passed, .cached = true },
        .{ .label = "//b/long:test", .status = .passed },
        .{ .label = "//c:smoke", .status = .failed, .exit_code = 3, .output = .{ .bytes = "boom" } },
        .{ .label = "//d:test", .status = .failed },
        .{ .label = "//e:test", .status = .timed_out },
        .{ .label = "//f:test", .status = .skipped },
        .{ .label = "//h:test", .status = .incompatible },
        .{ .label = "//g:test", .status = .flaky, .failed_attempts = &.{
            .{ .id = "//g:test#0", .number = 1, .timed_out = true, .log_path = null },
            .{ .id = "//g:test#0", .number = 2, .timed_out = false, .log_path = null },
        } },
    });
    try std.testing.expectEqualStrings(
        \\//a:test       PASSED (cached)
        \\//b/long:test  PASSED
        \\//c:smoke      FAILED (exit code 3)
        \\//d:test       FAILED
        \\//e:test       TIMED OUT
        \\//f:test       SKIPPED (a dependency failed)
        \\//h:test       INCOMPATIBLE (needs the target platform)
        \\//g:test       FLAKY (2 failed attempts)
        \\8 tests: 2 passed (1 cached), 1 flaky, 2 failed, 1 timed out, 1 skipped, 1 incompatible
        \\
    , buf.written());

    buf.clearRetainingCapacity();
    try writeSummary(&buf.writer, &.{.{ .label = "//a:test", .status = .passed }});
    try std.testing.expectEqualStrings("//a:test  PASSED\n1 test: 1 passed\n", buf.written());
}

test "writeFailureLogs prints failed and timed-out run steps, silent ones included, not failed actions or passes" {
    var buf: Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try writeFailureLogs(std.testing.io, &buf.writer, &.{
        .{ .label = "//a:test", .status = .passed },
        .{ .label = "//b:action", .status = .failed },
        .{ .label = "//c:smoke", .status = .failed, .ran = true, .exit_code = 3, .output = .{ .bytes = "out\nerr" } },
        .{ .label = "//d:slow", .status = .timed_out, .ran = true, .output = .{ .bytes = "started\n" } },
        .{ .label = "//d:silent", .status = .timed_out, .ran = true },
        .{ .label = "//d:build", .status = .timed_out },
        .{ .label = "//f:flaky", .status = .flaky, .failed_attempts = &.{
            .{ .id = "//f:flaky#0", .number = 1, .timed_out = false, .log_path = "/ws/.sindri/logs/f+flaky=0.attempt-1.log" },
            .{ .id = "//f:flaky", .number = 1, .timed_out = true, .log_path = "/ws/.sindri/logs/f+flaky=run.attempt-1.log" },
        } },
        .{ .label = "//g:flaky", .status = .flaky, .failed_attempts = &.{
            .{ .id = "//g:flaky#0", .number = 1, .timed_out = false, .log_path = null },
        } },
    }, &.{.{ .label = "//e:exe", .status = .failed, .exit_code = 1 }});
    try std.testing.expectEqualStrings(
        \\error: test //c:smoke failed (exit code 3); its output:
        \\out
        \\err
        \\error: test //d:slow timed out and was killed; its output:
        \\started
        \\error: test //d:silent timed out and was killed with no output
        \\error: run target //e:exe, which tests depend on, failed (exit code 1) with no output
        \\warning: test //f:flaky is flaky: it passed after 2 failed attempts; their logs:
        \\  /ws/.sindri/logs/f+flaky=0.attempt-1.log
        \\  /ws/.sindri/logs/f+flaky=run.attempt-1.log
        \\warning: test //g:flaky is flaky: it passed after 1 failed attempt
        \\
    , buf.written());
}

test "buildStates and status: a failure beats a timeout, which beats a skip, which beats incompatible; all hits are cached" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const dummy: scheduler.Action = .{ .argv = &.{}, .env = &.{}, .input_depset = 0, .outputs = &.{}, .platform_properties = &.{} };
    const nodes = [_]scheduler.ScheduledAction{
        .{ .id = "//a:t#0", .action = dummy, .depends_on = &.{} },
        .{ .id = "//a:t#1", .action = dummy, .depends_on = &.{} },
        .{ .id = "//b:t#0", .action = dummy, .depends_on = &.{} },
        .{ .id = "//b:t#1", .action = dummy, .depends_on = &.{} },
        .{ .id = "//c:t#0", .action = dummy, .depends_on = &.{} },
        .{ .id = "//d:t#0", .action = dummy, .depends_on = &.{} },
        .{ .id = "//d:t#1", .action = dummy, .depends_on = &.{} },
        .{ .id = "//e:t#0", .action = dummy, .depends_on = &.{} },
        .{ .id = "//f:t#0", .action = dummy, .depends_on = &.{} },
        .{ .id = "//f:t#1", .action = dummy, .depends_on = &.{} },
    };
    const retried = [_]scheduler.FailedAttempt{.{ .number = 1, .timed_out = true, .log_path = "/ws/.sindri/logs/d+t=0.attempt-1.log" }};
    const states = try buildStates(
        arena.allocator(),
        &nodes,
        &.{ .cached, .cached, .timed_out, .failed, .timed_out, .succeeded, .skipped, .incompatible, .skipped, .incompatible },
        &.{ &.{}, &.{}, &.{}, &.{}, &.{}, &retried, &.{}, &.{}, &.{}, &.{} },
    );
    const a = states.get("//a:t").?;
    try std.testing.expect(a.allCached());
    try std.testing.expectEqual(@as(?Status, null), a.status(.no));
    try std.testing.expectEqual(@as(?Status, .skipped), a.status(.failed));
    try std.testing.expectEqual(@as(?Status, .incompatible), a.status(.incompatible));
    try std.testing.expectEqual(@as(?Status, .failed), states.get("//b:t").?.status(.no));
    try std.testing.expectEqual(@as(?Status, .timed_out), states.get("//c:t").?.status(.failed));
    try std.testing.expectEqual(@as(?Status, .skipped), states.get("//d:t").?.status(.no));
    try std.testing.expectEqual(@as(?Status, .incompatible), states.get("//e:t").?.status(.no));
    try std.testing.expectEqual(@as(?Status, .skipped), states.get("//e:t").?.status(.failed));
    try std.testing.expectEqual(@as(?Status, .skipped), states.get("//f:t").?.status(.incompatible));
    try std.testing.expect(!states.get("//d:t").?.allCached());
    const d_tries = states.get("//d:t").?.failed_attempts;
    try std.testing.expectEqual(@as(usize, 1), d_tries.len);
    try std.testing.expectEqualStrings("//d:t#0", d_tries[0].id);
    try std.testing.expect(d_tries[0].timed_out);
    try std.testing.expectEqual(@as(usize, 0), a.failed_attempts.len);
    try std.testing.expect(!(BuildState{}).allCached());
}

test "prune keeps the cone's actions and renumbers their dependencies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var deps: std.StringHashMapUnmanaged([]const []const u8) = .empty;
    try deps.put(a, "//t:test", &.{"//lib:lib"});
    try deps.put(a, "//lib:lib", &.{});
    try deps.put(a, "//other:check", &.{"//lib:lib"});
    const keep = try cone(a, &.{"//t:test"}, &deps);
    try std.testing.expectEqual(@as(u32, 2), keep.count());

    const dummy: scheduler.Action = .{ .argv = &.{}, .env = &.{}, .input_depset = 0, .outputs = &.{}, .platform_properties = &.{} };
    const nodes = [_]scheduler.ScheduledAction{
        .{ .id = "//other:check#0", .action = dummy, .depends_on = &.{1} },
        .{ .id = "//lib:lib#0", .action = dummy, .depends_on = &.{} },
        .{ .id = "//other:check#1", .action = dummy, .depends_on = &.{ 0, 1 } },
        .{ .id = "//t:test#0", .action = dummy, .depends_on = &.{1} },
        .{ .id = "//t:test#1", .action = dummy, .depends_on = &.{ 1, 3 } },
    };
    const kept = try prune(a, &nodes, &keep);
    try std.testing.expectEqual(@as(usize, 3), kept.len);
    try std.testing.expectEqualStrings("//lib:lib#0", kept[0].id);
    try std.testing.expectEqualStrings("//t:test#0", kept[1].id);
    try std.testing.expectEqualSlices(usize, &.{0}, kept[1].depends_on);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, kept[2].depends_on);
}

test "writeRunAttemptLog says which try failed and how, then its output" {
    var buf: Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try writeRunAttemptLog(std.testing.io, &buf.writer, .{ .label = "//s:smoke", .status = .failed, .exit_code = 2, .output = .{ .bytes = "boom" } }, 1);
    try writeRunAttemptLog(std.testing.io, &buf.writer, .{ .label = "//s:smoke", .status = .timed_out }, 2);
    try std.testing.expectEqualStrings(
        \\test //s:smoke attempt 1 failed (exit code 2); its output:
        \\boom
        \\test //s:smoke attempt 2 timed out and was killed with no output
        \\
    , buf.written());
}
