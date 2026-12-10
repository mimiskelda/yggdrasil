const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const diagnostic = @import("../diagnostic/diagnostic.zig");
const timeout_mod = @import("../loader/timeout.zig");
const Stream = @import("captured_stream.zig").Stream;

pub const Termination = union(enum) {
    exited: i32,
    signal: u32,
    timed_out: u64,
    remote_timed_out: ?u64,
    unknown,
};

pub const ActionFailure = struct {
    allocator: ?Allocator = null,
    io: ?Io = null,
    term: Termination = .unknown,
    stdout: Stream = .empty,
    stderr: Stream = .empty,

    pub fn record(
        self: *ActionFailure,
        allocator: Allocator,
        term: Termination,
        stdout: []const u8,
        stderr: []const u8,
    ) Allocator.Error!void {
        const out = try allocator.dupe(u8, stdout);
        errdefer allocator.free(out);
        const err = try allocator.dupe(u8, stderr);
        self.deinit();
        self.* = .{ .allocator = allocator, .term = term, .stdout = .{ .bytes = out }, .stderr = .{ .bytes = err } };
    }

    pub fn recordStreams(self: *ActionFailure, io: Io, allocator: Allocator, term: Termination, stdout: Stream, stderr: Stream) void {
        self.deinit();
        self.* = .{ .allocator = allocator, .io = io, .term = term, .stdout = stdout, .stderr = stderr };
    }

    pub fn isRecorded(self: *const ActionFailure) bool {
        return self.allocator != null;
    }

    pub fn deinit(self: *ActionFailure) void {
        if (self.allocator) |a| for ([_]Stream{ self.stdout, self.stderr }) |st| switch (st) {
            .bytes => |b| a.free(b),
            .file => |f| f.file.close(self.io.?),
        };
        self.* = .{};
    }
};

pub const Limits = struct {
    max_lines: usize = 40,
    max_bytes: usize = 8 * 1024,
};

pub const Report = struct {
    label: []const u8,
    argv: []const []const u8,
    term: Termination,
    stdout: []const u8,
    stderr: []const u8,
    stdout_skipped: u64 = 0,
    stderr_skipped: u64 = 0,
    limits: ?Limits = .{},
    log_path: ?[]const u8 = null,
};

pub const Tail = struct {
    text: []const u8,
    omitted_bytes: usize,
};

pub fn tail(bytes: []const u8, limits: Limits) Tail {
    const body_end = if (bytes.len > 0 and bytes[bytes.len - 1] == '\n') bytes.len - 1 else bytes.len;
    var start: usize = 0;
    var lines: usize = 0;
    var i = body_end;
    while (i > 0) : (i -= 1) {
        if (bytes[i - 1] == '\n') {
            lines += 1;
            if (lines >= limits.max_lines) {
                start = i;
                break;
            }
        }
    }
    if (limits.max_lines == 0) start = bytes.len;

    if (bytes.len - start > limits.max_bytes) {
        const cut = bytes.len - limits.max_bytes;
        if (std.mem.findScalarPos(u8, bytes[0..body_end], cut, '\n')) |nl| {
            start = nl + 1;
        } else {
            start = cut;
            while (start < bytes.len and (bytes[start] & 0xC0) == 0x80) start += 1;
        }
    }
    return .{ .text = bytes[start..], .omitted_bytes = start };
}

pub fn writeReport(w: *Io.Writer, r: Report) Io.Writer.Error!void {
    try writeHeader(w, r.label, r.argv, r.term);
    try writeStream(w, "stderr", r.stderr, r.stderr_skipped, r.limits, r.log_path != null);
    try writeStream(w, "stdout", r.stdout, r.stdout_skipped, r.limits, r.log_path != null);
    if (r.log_path) |p| try w.print("  full output: {s}\n", .{p});
}

fn writeHeader(w: *Io.Writer, label: []const u8, argv: []const []const u8, term: Termination) Io.Writer.Error!void {
    try w.print("action {s} failed (", .{label});
    try writeTermination(w, term);
    try w.writeAll(")\n  command:");
    for (argv) |arg| {
        try w.writeByte(' ');
        try writeShellQuoted(w, arg);
    }
    try w.writeByte('\n');
}

pub fn writeFullReport(
    io: Io,
    w: *Io.Writer,
    label: []const u8,
    argv: []const []const u8,
    failure: *const ActionFailure,
) !void {
    try writeHeader(w, label, argv, failure.term);
    try writeFullStream(io, w, "stderr", failure.stderr);
    try writeFullStream(io, w, "stdout", failure.stdout);
}

fn writeFullStream(io: Io, w: *Io.Writer, name: []const u8, s: Stream) !void {
    switch (s) {
        .bytes => |b| return writeStream(w, name, b, 0, null, false),
        .file => {},
    }
    if (s.len() == 0) return w.print("  {s}: (empty)\n", .{name});
    try w.print("  {s}:\n", .{name});
    var ind: Indenter = .{ .w = w };
    try s.forEachChunk(io, &ind);
    try ind.finish();
}

const Indenter = struct {
    w: *Io.Writer,
    started: bool = false,
    pending: u64 = 0,

    pub fn write(self: *Indenter, chunk: []const u8) Io.Writer.Error!void {
        var rest = chunk;
        while (rest.len > 0) {
            const nl = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
            if (nl > 0) {
                if (!self.started) try self.w.writeAll("    ");
                self.started = true;
                while (self.pending > 0) : (self.pending -= 1) try self.w.writeAll("\n    ");
                try self.w.writeAll(rest[0..nl]);
            }
            if (nl < rest.len) {
                self.pending += 1;
                rest = rest[nl + 1 ..];
            } else rest = rest[rest.len..];
        }
    }

    fn finish(self: *Indenter) Io.Writer.Error!void {
        try self.w.writeAll(if (self.started) "\n" else "    \n");
    }
};

fn writeTermination(w: *Io.Writer, term: Termination) Io.Writer.Error!void {
    switch (term) {
        .exited => |code| try w.print("exit code {d}", .{code}),
        .signal => |sig| try w.print("killed by signal {d}", .{sig}),
        .timed_out => |secs| try w.print("timed out after {f}; killed with its process group", .{timeout_mod.fmt(secs)}),
        .remote_timed_out => |limit| if (limit) |secs|
            try w.print("timed out after {f} on the remote worker", .{timeout_mod.fmt(secs)})
        else
            try w.writeAll("timed out on the remote worker at its own limit"),
        .unknown => try w.writeAll("abnormal termination"),
    }
}

fn writeStream(
    w: *Io.Writer,
    name: []const u8,
    bytes: []const u8,
    skipped: u64,
    limits: ?Limits,
    has_log: bool,
) Io.Writer.Error!void {
    if (bytes.len == 0 and skipped == 0) {
        try w.print("  {s}: (empty)\n", .{name});
        return;
    }
    const shown: Tail = if (limits) |l| tail(bytes, l) else .{ .text = bytes, .omitted_bytes = 0 };
    const omitted = skipped + shown.omitted_bytes;
    try w.print("  {s}:\n", .{name});
    if (omitted > 0) {
        try w.print("    \u{2026} {d} bytes truncated", .{omitted});
        if (has_log) try w.writeAll("; full output in the log below");
        try w.writeByte('\n');
    }
    const text = std.mem.trimEnd(u8, shown.text, "\n");
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        try w.print("    {s}\n", .{line});
    }
}

pub fn writeShellQuoted(w: *Io.Writer, arg: []const u8) Io.Writer.Error!void {
    const safe = arg.len > 0 and for (arg) |c| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "_@%+=:,./-", c) != null)) break false;
    } else true;
    if (safe) return w.writeAll(arg);
    try w.writeByte('\'');
    for (arg) |c| {
        if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
    }
    try w.writeByte('\'');
}

pub fn logFileName(allocator: Allocator, label: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var rest = label;
    if (std.mem.startsWith(u8, label, "//")) {
        rest = label[2..];
        if (rest.len == 0) try out.append(allocator, '%');
    } else if (std.mem.startsWith(u8, label, "@")) {
        rest = label[1..];
        try out.append(allocator, '@');
    } else {
        try out.appendSlice(allocator, "%%");
    }
    for (rest) |c| switch (c) {
        'a'...'z', '0'...'9', '-' => try out.append(allocator, c),
        '/' => try out.append(allocator, '_'),
        ':' => try out.append(allocator, '+'),
        '#' => try out.append(allocator, '='),
        else => try out.print(allocator, "%{X:0>2}", .{c}),
    };
    try out.appendSlice(allocator, ".log");
    return out.toOwnedSlice(allocator);
}

pub const PersistOptions = struct {
    workspace_root: ?[]const u8 = null,
    truncate: bool = true,
    attempt: ?u32 = null,
};

pub fn persist(
    io: Io,
    gpa: Allocator,
    diag: ?*diagnostic.Diagnostic,
    opts: PersistOptions,
    label: []const u8,
    argv: []const []const u8,
    failure: *const ActionFailure,
) ?[]u8 {
    const log_path = saveLog(io, gpa, opts, label, argv, failure);
    const d = diag orelse return log_path;

    var buf: Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    if (opts.truncate) {
        const limits: Limits = .{};
        var out_buf: [limits.max_bytes + 1]u8 = undefined;
        var err_buf: [limits.max_bytes + 1]u8 = undefined;
        const out = failure.stdout.readTail(io, &out_buf) catch "";
        const err = failure.stderr.readTail(io, &err_buf) catch "";
        writeReport(&buf.writer, .{
            .label = label,
            .argv = argv,
            .term = failure.term,
            .stdout = out,
            .stderr = err,
            .stdout_skipped = failure.stdout.len() - out.len,
            .stderr_skipped = failure.stderr.len() - err.len,
            .limits = limits,
            .log_path = log_path,
        }) catch return log_path;
    } else if (log_path) |p| {
        writeInclude(io, &buf.writer, p) catch return log_path;
        buf.writer.print("  full output: {s}\n", .{p}) catch return log_path;
    } else {
        writeFullReport(io, &buf.writer, label, argv, failure) catch return log_path;
    }
    d.set("{s}", .{std.mem.trimEnd(u8, buf.written(), "\n")});
    return log_path;
}

pub fn persistLog(
    io: Io,
    gpa: Allocator,
    opts: PersistOptions,
    label: []const u8,
    argv: []const []const u8,
    failure: *const ActionFailure,
) ?[]u8 {
    return saveLog(io, gpa, opts, label, argv, failure);
}

fn saveLog(io: Io, gpa: Allocator, opts: PersistOptions, label: []const u8, argv: []const []const u8, failure: *const ActionFailure) ?[]u8 {
    const root = opts.workspace_root orelse return null;
    return writeLog(io, gpa, root, label, argv, failure, opts.attempt) catch null;
}

pub fn attemptLogFileName(allocator: Allocator, label: []const u8, attempt: ?u32) Allocator.Error![]u8 {
    const name = try logFileName(allocator, label);
    const n = attempt orelse return name;
    defer allocator.free(name);
    return std.fmt.allocPrint(allocator, "{s}.attempt-{d}.log", .{ name[0 .. name.len - ".log".len], n });
}

fn writeLog(
    io: Io,
    gpa: Allocator,
    root: []const u8,
    label: []const u8,
    argv: []const []const u8,
    failure: *const ActionFailure,
    attempt: ?u32,
) ![]u8 {
    const name = try attemptLogFileName(gpa, label, attempt);
    defer gpa.free(name);
    const path = try Io.Dir.path.join(gpa, &.{ root, ".sindri", "logs", name });
    errdefer gpa.free(path);

    var root_dir = try Io.Dir.openDirAbsolute(io, root, .{});
    defer root_dir.close(io);
    try root_dir.createDirPath(io, ".sindri/logs");
    const rel = try Io.Dir.path.join(gpa, &.{ ".sindri", "logs", name });
    defer gpa.free(rel);
    var file = try root_dir.createFile(io, rel, .{ .truncate = true });
    defer file.close(io);
    var write_buf: [16 * 1024]u8 = undefined;
    var fw = file.writer(io, &write_buf);
    writeFullReport(io, &fw.interface, label, argv, failure) catch |err| switch (err) {
        error.WriteFailed => return fw.err orelse err,
        else => return err,
    };
    try fw.interface.flush();
    return path;
}

fn renderAlloc(gpa: Allocator, r: Report) ![]u8 {
    var buf: Io.Writer.Allocating = .init(gpa);
    errdefer buf.deinit();
    try writeReport(&buf.writer, r);
    return buf.toOwnedSlice();
}

var include_key: [16]u8 = undefined;
var include_key_state: std.atomic.Value(u8) = .init(0);

fn includeKey(io: Io) *const [16]u8 {
    while (true) switch (include_key_state.load(.acquire)) {
        2 => return &include_key,
        0 => if (include_key_state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
            io.random(&include_key);
            include_key_state.store(2, .release);
        },
        else => std.atomic.spinLoopHint(),
    };
}

fn includeMarker(key: *const [16]u8) [2 + 2 * key.len]u8 {
    var out: [2 + 2 * key.len]u8 = undefined;
    out[0] = 0;
    out[out.len - 1] = 0;
    out[1 .. out.len - 1].* = std.fmt.bytesToHex(key.*, .lower);
    return out;
}

pub fn writeInclude(io: Io, w: *Io.Writer, path: []const u8) Io.Writer.Error!void {
    try w.writeAll(&includeMarker(includeKey(io)));
    try w.writeAll(path);
    try w.writeByte(0);
}

pub fn writeMessage(io: Io, w: *Io.Writer, message: []const u8) Io.Writer.Error!void {
    if (include_key_state.load(.acquire) != 2) return w.writeAll(message);
    const marker = includeMarker(&include_key);
    var rest = message;
    while (std.mem.find(u8, rest, &marker)) |start| {
        const path_start = start + marker.len;
        const end = std.mem.findScalarPos(u8, rest, path_start, 0) orelse break;
        try w.writeAll(rest[0..start]);
        const path = rest[path_start..end];
        copyFile(io, w, path) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            else => try w.print("(the report in {s} cannot be read: {s})\n", .{ path, @errorName(err) }),
        };
        rest = rest[end + 1 ..];
    }
    try w.writeAll(rest);
}

fn copyFile(io: Io, w: *Io.Writer, path: []const u8) !void {
    const file = try Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    var buf: [16 * 1024]u8 = undefined;
    var off: u64 = 0;
    while (true) {
        const n = try file.readPositional(io, &.{&buf}, off);
        if (n == 0) return;
        try w.writeAll(buf[0..n]);
        off += n;
    }
}

test "writeReport shows label, quoted command, exit code and both streams" {
    const gpa = std.testing.allocator;
    const text = try renderAlloc(gpa, .{
        .label = "//apps/c:out#0",
        .argv = &.{ "/bin/sh", "-c", "echo it's broken >&2; exit 3" },
        .term = .{ .exited = 3 },
        .stdout = "",
        .stderr = "it's broken\n",
        .log_path = "/ws/.sindri/logs/apps_c+out=0.log",
    });
    defer gpa.free(text);
    try std.testing.expectEqualStrings(
        \\action //apps/c:out#0 failed (exit code 3)
        \\  command: /bin/sh -c 'echo it'\''s broken >&2; exit 3'
        \\  stderr:
        \\    it's broken
        \\  stdout: (empty)
        \\  full output: /ws/.sindri/logs/apps_c+out=0.log
        \\
    , text);
}

test "writeReport reports signals" {
    const gpa = std.testing.allocator;
    const text = try renderAlloc(gpa, .{
        .label = "//a:b#1",
        .argv = &.{"tool"},
        .term = .{ .signal = 9 },
        .stdout = "partial",
        .stderr = "",
    });
    defer gpa.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "action //a:b#1 failed (killed by signal 9)\n  command: tool\n"));
    try std.testing.expect(std.mem.find(u8, text, "  stdout:\n    partial\n") != null);
}

test "writeReport reports a timeout with the limit and the output so far" {
    const gpa = std.testing.allocator;
    const text = try renderAlloc(gpa, .{
        .label = "//apps/c:test#0",
        .argv = &.{ "bun", "test" },
        .term = .{ .timed_out = 600 },
        .stdout = "1 pass\n",
        .stderr = "",
    });
    defer gpa.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "action //apps/c:test#0 failed (timed out after 10m; killed with its process group)\n"));
    try std.testing.expect(std.mem.find(u8, text, "  stdout:\n    1 pass\n") != null);
}

test "writeReport reports a remote worker's timeout with the limit and the output so far" {
    const gpa = std.testing.allocator;
    const text = try renderAlloc(gpa, .{
        .label = "//apps/c:test#0",
        .argv = &.{ "bun", "test" },
        .term = .{ .remote_timed_out = 90 },
        .stdout = "1 pass\n",
        .stderr = "",
    });
    defer gpa.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "action //apps/c:test#0 failed (timed out after 90s on the remote worker)\n"));
    try std.testing.expect(std.mem.find(u8, text, "  stdout:\n    1 pass\n") != null);
}

test "writeReport keeps the last lines of long output and points at the log" {
    const gpa = std.testing.allocator;
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(gpa);
    for (0..100) |n| try long.print(gpa, "line {d}\n", .{n});

    const text = try renderAlloc(gpa, .{
        .label = "//a:b#0",
        .argv = &.{"tool"},
        .term = .{ .exited = 1 },
        .stdout = "",
        .stderr = long.items,
        .limits = .{ .max_lines = 3, .max_bytes = 1024 },
        .log_path = "/ws/.sindri/logs/a+b=0.log",
    });
    defer gpa.free(text);

    const omitted = long.items.len - "line 97\nline 98\nline 99\n".len;
    const expected = try std.fmt.allocPrint(gpa,
        \\  stderr:
        \\    … {d} bytes truncated; full output in the log below
        \\    line 97
        \\    line 98
        \\    line 99
        \\  stdout: (empty)
        \\  full output: /ws/.sindri/logs/a+b=0.log
        \\
    , .{omitted});
    defer gpa.free(expected);
    try std.testing.expect(std.mem.find(u8, text, expected) != null);
    try std.testing.expect(std.mem.find(u8, text, "line 96") == null);

    const full = try renderAlloc(gpa, .{
        .label = "//a:b#0",
        .argv = &.{"tool"},
        .term = .{ .exited = 1 },
        .stdout = "",
        .stderr = long.items,
        .limits = null,
    });
    defer gpa.free(full);
    try std.testing.expect(std.mem.find(u8, full, "    line 0\n") != null);
    try std.testing.expect(std.mem.find(u8, full, "truncated") == null);
}

test "tail caps bytes at a line boundary, or mid-line without splitting UTF-8" {
    const t = tail("aaaa\nbbbb\ncccc\n", .{ .max_lines = 10, .max_bytes = 7 });
    try std.testing.expectEqualStrings("cccc\n", t.text);
    try std.testing.expectEqual(@as(usize, 10), t.omitted_bytes);

    const u = tail("ééééé", .{ .max_lines = 10, .max_bytes = 5 });
    try std.testing.expectEqualStrings("éé", u.text);
    try std.testing.expectEqual(@as(usize, 6), u.omitted_bytes);

    const short = tail("ok\n", .{});
    try std.testing.expectEqualStrings("ok\n", short.text);
    try std.testing.expectEqual(@as(usize, 0), short.omitted_bytes);
}

test "attemptLogFileName gives each try its own log" {
    const gpa = std.testing.allocator;
    const second = try attemptLogFileName(gpa, "//apps/c:out#0", 2);
    defer gpa.free(second);
    try std.testing.expectEqualStrings("apps_c+out=0.attempt-2.log", second);
    const plain = try attemptLogFileName(gpa, "//apps/c:out#0", null);
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("apps_c+out=0.log", plain);
}

test "logFileName maps each label to a readable name of its own" {
    const gpa = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "//apps/c:out#0", "apps_c+out=0.log" },
        .{ "//apps/c:out#run", "apps_c+out=run.log" },
        .{ "@tools//bin:zig-cc#12", "@tools__bin+zig-cc=12.log" },
        .{ "//a:b_c#0", "a+b%5Fc=0.log" },
        .{ "//a_b:c#0", "a%5Fb+c=0.log" },
        .{ "//a:B.x", "a+%42%2Ex.log" },
        .{ "//..:x", "%2E%2E+x.log" },
        .{ "//", "%.log" },
        .{ "", "%%.log" },
    };
    for (cases) |c| {
        const name = try logFileName(gpa, c[0]);
        defer gpa.free(name);
        try std.testing.expectEqualStrings(c[1], name);
    }
}

test "logFileName gives labels that differ only in separators, case or prefix distinct names" {
    const gpa = std.testing.allocator;
    const labels = [_][]const u8{
        "//a:b_c#0", "//a_b:c#0",  "//a/b:c#0",       "//a:b/c#0",       "//a:b:c#0",   "//a:b#c#0",
        "//a:b-c#0", "//a:b.c#0",  "//a:b c#0",       "//a:bc#0",        "//a:b_c#run", "//a_b:c#run",
        "//a:x#0",   "//a:X#0",    "//a:x",           "a:x",             "@a:x",        "//@a:x",
        "@r//a:x#0", "//r//a:x#0", "///a:x",          "/a:x",            "//",          "",
        "//a:x%41",  "//a:xA",     "//a:x.attempt-1", "//a:x+attempt-1",
    };
    var names: [labels.len][]u8 = undefined;
    for (labels, &names) |l, *n| n.* = try logFileName(gpa, l);
    defer for (names) |n| gpa.free(n);
    for (names, 0..) |a, i| {
        try std.testing.expect(!std.mem.startsWith(u8, a, "."));
        try std.testing.expect(std.mem.findScalar(u8, a[0 .. a.len - ".log".len], '.') == null);
        for (names[i + 1 ..]) |b| try std.testing.expect(!std.ascii.eqlIgnoreCase(a, b));
    }
}

test "persist writes the full log and records the truncated report" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var failure: ActionFailure = .{};
    defer failure.deinit();
    var stderr: std.ArrayList(u8) = .empty;
    defer stderr.deinit(gpa);
    try stderr.appendSlice(gpa, "first\n");
    try stderr.appendNTimes(gpa, 'x', 20000);
    try stderr.appendSlice(gpa, "\nlast\n");
    try failure.record(gpa, .{ .exited = 2 }, "", stderr.items);

    var diag = diagnostic.Diagnostic.init(gpa);
    defer diag.deinit();
    if (persist(io, gpa, &diag, .{ .workspace_root = root }, "//p:t#0", &.{"tool"}, &failure)) |p| gpa.free(p);

    const msg = diag.get().?;
    try std.testing.expect(std.mem.find(u8, msg, "exit code 2") != null);
    try std.testing.expect(std.mem.find(u8, msg, "    last") != null);
    try std.testing.expect(std.mem.find(u8, msg, "first") == null);
    try std.testing.expect(std.mem.find(u8, msg, ".sindri/logs/p+t=0.log") != null);

    const log = try tmp.dir.readFileAlloc(io, ".sindri/logs/p+t=0.log", gpa, .limited(1 << 20));
    defer gpa.free(log);
    try std.testing.expect(std.mem.find(u8, log, "    first\n") != null);
    try std.testing.expect(std.mem.find(u8, log, "    last\n") != null);
    try std.testing.expect(std.mem.find(u8, log, "truncated") == null);
}

fn fileFailure(io: Io, gpa: Allocator, dir: Io.Dir, term: Termination, stdout: []const u8, stderr: []const u8) !ActionFailure {
    var streams: [2]Stream = undefined;
    for ([_][]const u8{ stdout, stderr }, [_][]const u8{ "out", "err" }, &streams) |bytes, name, *s| {
        try dir.writeFile(io, .{ .sub_path = name, .data = bytes });
        s.* = .{ .file = .{ .file = try dir.openFile(io, name, .{}), .digest = .fromBytes(bytes) } };
    }
    var f: ActionFailure = .{};
    f.recordStreams(io, gpa, term, streams[0], streams[1]);
    return f;
}

test "a file stream renders exactly as the same bytes in memory, in the log and in the report" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    var prng = std.Random.DefaultPrng.init(639);
    while (big.items.len < 100 * 1024) {
        const r = prng.random();
        try big.appendNTimes(gpa, 'a' + r.uintLessThan(u8, 26), r.uintLessThan(usize, 300));
        try big.appendNTimes(gpa, '\n', r.uintLessThan(usize, 4));
    }
    try big.appendSlice(gpa, "\n\n\n");
    const cases = [_][]const u8{ "", "\n", "\n\nx", "a\nb", "a\n\nb\n\n", "tail-without-newline", big.items };
    for (cases) |out| for (cases) |err| {
        var mem: ActionFailure = .{};
        defer mem.deinit();
        try mem.record(gpa, .{ .exited = 1 }, out, err);
        var file = try fileFailure(io, gpa, tmp.dir, .{ .exited = 1 }, out, err);
        defer file.deinit();

        var texts: [2][3][]u8 = undefined;
        for ([_]*ActionFailure{ &mem, &file }, 0..) |f, i| {
            var diag = diagnostic.Diagnostic.init(gpa);
            defer diag.deinit();
            if (persist(io, gpa, &diag, .{ .workspace_root = root }, "//p:t#0", &.{"tool"}, f)) |p| gpa.free(p);
            texts[i][0] = try gpa.dupe(u8, diag.get().?);
            texts[i][1] = try tmp.dir.readFileAlloc(io, ".sindri/logs/p+t=0.log", gpa, .unlimited);
            if (persist(io, gpa, &diag, .{ .workspace_root = root, .truncate = false }, "//p:t#0", &.{"tool"}, f)) |p| gpa.free(p);
            var ci: Io.Writer.Allocating = .init(gpa);
            defer ci.deinit();
            try writeMessage(io, &ci.writer, diag.get().?);
            texts[i][2] = try ci.toOwnedSlice();
        }
        defer for (texts) |set| for (set) |t| gpa.free(t);
        for (texts[0], texts[1]) |a, b| try std.testing.expectEqualStrings(a, b);

        const full = try renderAlloc(gpa, .{ .label = "//p:t#0", .argv = &.{"tool"}, .term = .{ .exited = 1 }, .stdout = out, .stderr = err, .limits = null });
        defer gpa.free(full);
        try std.testing.expectEqualStrings(full, texts[1][1]);
        const log_line = try std.fmt.allocPrint(gpa, "  full output: {s}/.sindri/logs/p+t=0.log", .{root});
        defer gpa.free(log_line);
        const ci_report = try std.mem.concat(gpa, u8, &.{ full, log_line });
        defer gpa.free(ci_report);
        try std.testing.expectEqualStrings(ci_report, texts[1][2]);
    };
}

test "writeMessage streams an included file in place and leaves other text alone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "report.log", .data = "line 1\nline 2\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "report.log", gpa);
    defer gpa.free(path);

    var msg: Io.Writer.Allocating = .init(gpa);
    defer msg.deinit();
    try msg.writer.writeAll("before\n");
    try writeInclude(io, &msg.writer, path);
    try msg.writer.writeAll("after\x00forged\x00\n");
    try writeInclude(io, &msg.writer, "/nonexistent/sindri-report.log");

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try writeMessage(io, &out.writer, msg.written());
    try std.testing.expectEqualStrings(
        "before\nline 1\nline 2\nafter\x00forged\x00\n(the report in /nonexistent/sindri-report.log cannot be read: FileNotFound)\n",
        out.written(),
    );
}
