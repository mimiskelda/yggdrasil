const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Category = enum {
    phase,
    target,
    action,
    run,
};

pub const Cache = enum { hit, miss };

pub const Args = struct {
    target: ?[]const u8 = null,
    cache: ?Cache = null,
    queue_ns: ?i96 = null,
};

pub const Event = struct {
    name: []const u8,
    cat: Category,
    start_ns: i96,
    dur_ns: i96,
    tid: std.Thread.Id,
    args: Args,
};

pub fn now(io: Io) i96 {
    return Io.Timestamp.now(io, .awake).nanoseconds;
}

pub const Trace = struct {
    arena: std.heap.ArenaAllocator,
    events: std.ArrayList(Event) = .empty,
    origin_ns: i96,
    main_tid: std.Thread.Id,
    command: []const u8,
    dropped: usize = 0,
    lock: std.atomic.Mutex = .unlocked,

    pub fn init(gpa: Allocator, origin_ns: i96, command: []const u8) Trace {
        return .{
            .arena = .init(gpa),
            .origin_ns = origin_ns,
            .main_tid = std.Thread.getCurrentId(),
            .command = command,
        };
    }

    pub fn deinit(self: *Trace) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn span(self: *Trace, name: []const u8, cat: Category, start_ns: i96, end_ns: i96, args: Args) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        defer self.lock.unlock();
        self.record(name, cat, start_ns, end_ns, args) catch {
            self.dropped += 1;
        };
    }

    fn record(self: *Trace, name: []const u8, cat: Category, start_ns: i96, end_ns: i96, args: Args) !void {
        const a = self.arena.allocator();
        var owned = args;
        if (args.target) |t| owned.target = try a.dupe(u8, t);
        const name_copy = try a.dupe(u8, name);
        try self.events.append(a, .{
            .name = name_copy,
            .cat = cat,
            .start_ns = start_ns,
            .dur_ns = @max(end_ns - start_ns, 0),
            .tid = std.Thread.getCurrentId(),
            .args = owned,
        });
    }

    pub fn writeJson(self: *const Trace, gpa: Allocator, w: *Io.Writer) !void {
        var tids: std.ArrayList(std.Thread.Id) = .empty;
        defer tids.deinit(gpa);
        try tids.append(gpa, self.main_tid);
        for (self.events.items) |e| {
            if (std.mem.findScalar(std.Thread.Id, tids.items, e.tid) == null) try tids.append(gpa, e.tid);
        }

        var s: std.json.Stringify = .{ .writer = w };
        try s.beginObject();
        try s.objectField("displayTimeUnit");
        try s.write("ms");
        try s.objectField("otherData");
        try s.beginObject();
        try s.objectField("command");
        try s.write(self.command);
        try s.objectField("dropped_events");
        try s.write(self.dropped);
        try s.endObject();
        try s.objectField("traceEvents");
        try s.beginArray();

        var name_buf: [32]u8 = undefined;
        const process_name = try std.fmt.bufPrint(&name_buf, "sindri {s}", .{self.command});
        try writeMetadata(&s, "process_name", 1, "name", .{ .string = process_name });
        for (tids.items, 1..) |_, small_tid| {
            var thread_buf: [32]u8 = undefined;
            const thread_name = if (small_tid == 1) "main" else try std.fmt.bufPrint(&thread_buf, "worker {d}", .{small_tid - 1});
            try writeMetadata(&s, "thread_name", small_tid, "name", .{ .string = thread_name });
            try writeMetadata(&s, "thread_sort_index", small_tid, "sort_index", .{ .integer = @intCast(small_tid) });
        }

        for (self.events.items) |e| {
            const small_tid = std.mem.findScalar(std.Thread.Id, tids.items, e.tid).? + 1;
            try s.beginObject();
            try s.objectField("name");
            try s.write(e.name);
            try s.objectField("cat");
            try s.write(@tagName(e.cat));
            try s.objectField("ph");
            try s.write("X");
            try s.objectField("pid");
            try s.write(1);
            try s.objectField("tid");
            try s.write(small_tid);
            try s.objectField("ts");
            try s.print("{d:.3}", .{us(e.start_ns - self.origin_ns)});
            try s.objectField("dur");
            try s.print("{d:.3}", .{us(e.dur_ns)});
            try s.objectField("args");
            try s.beginObject();
            if (e.args.target) |t| {
                try s.objectField("target");
                try s.write(t);
            }
            if (e.args.cache) |c| {
                try s.objectField("cache");
                try s.write(@tagName(c));
            }
            if (e.args.queue_ns) |q| {
                try s.objectField("queue_ms");
                try s.print("{d:.3}", .{us(q) / std.time.us_per_ms});
                try s.objectField("run_ms");
                try s.print("{d:.3}", .{us(e.dur_ns) / std.time.us_per_ms});
            }
            try s.endObject();
            try s.endObject();
        }

        try s.endArray();
        try s.endObject();
        try w.writeByte('\n');
        try w.flush();
    }
};

const MetaValue = union(enum) { string: []const u8, integer: i64 };

fn writeMetadata(s: *std.json.Stringify, name: []const u8, tid: usize, key: []const u8, value: MetaValue) !void {
    try s.beginObject();
    try s.objectField("name");
    try s.write(name);
    try s.objectField("ph");
    try s.write("M");
    try s.objectField("pid");
    try s.write(1);
    try s.objectField("tid");
    try s.write(tid);
    try s.objectField("args");
    try s.beginObject();
    try s.objectField(key);
    switch (value) {
        .string => |v| try s.write(v),
        .integer => |v| try s.write(v),
    }
    try s.endObject();
    try s.endObject();
}

fn us(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_us;
}

test "writeJson emits named threads and complete spans with action args" {
    const gpa = std.testing.allocator;
    var trace: Trace = .init(gpa, 1_000, "build");
    defer trace.deinit();
    trace.span("analysis", .phase, 1_000, 2_501_000, .{});
    trace.span("//a:gen#0", .action, 3_000_000, 4_000_000, .{ .target = "//a:gen", .cache = .miss, .queue_ns = 250_000 });

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try trace.writeJson(gpa, &out.writer);

    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.written(), .{});
    defer parsed.deinit();
    const events = parsed.value.object.get("traceEvents").?.array.items;

    var spans: usize = 0;
    var saw_main = false;
    for (events) |e| {
        const obj = e.object;
        const ph = obj.get("ph").?.string;
        if (std.mem.eql(u8, ph, "M")) {
            if (std.mem.eql(u8, obj.get("name").?.string, "thread_name") and
                std.mem.eql(u8, obj.get("args").?.object.get("name").?.string, "main")) saw_main = true;
            continue;
        }
        try std.testing.expectEqualStrings("X", ph);
        spans += 1;
        const name = obj.get("name").?.string;
        if (std.mem.eql(u8, name, "analysis")) {
            try std.testing.expectEqual(@as(f64, 0), number(obj.get("ts").?));
            try std.testing.expectEqual(@as(f64, 2500), number(obj.get("dur").?));
        } else {
            try std.testing.expectEqualStrings("//a:gen#0", name);
            try std.testing.expectEqualStrings("action", obj.get("cat").?.string);
            const args = obj.get("args").?.object;
            try std.testing.expectEqualStrings("//a:gen", args.get("target").?.string);
            try std.testing.expectEqualStrings("miss", args.get("cache").?.string);
            try std.testing.expectEqual(@as(f64, 0.25), number(args.get("queue_ms").?));
            try std.testing.expectEqual(@as(f64, 1), number(args.get("run_ms").?));
        }
    }
    try std.testing.expect(saw_main);
    try std.testing.expectEqual(@as(usize, 2), spans);
}

pub fn number(v: std.json.Value) f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch std.math.nan(f64),
        else => std.math.nan(f64),
    };
}
