const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const json_version = 1;

pub const Sink = struct {
    line: ?*Io.Writer = null,
    json: ?*Io.Writer = null,
    command: []const u8 = "build",
    execution_platform: ?Platform = null,
    capture: ?*Capture = null,

    pub fn enabled(self: Sink) bool {
        return self.line != null or self.json != null or self.capture != null;
    }
};

pub const Capture = struct {
    counters: BuildCounters = .{},
    phases: BuildPhases = .{},
};

pub const Platform = struct {
    os: []const u8,
    arch: []const u8,
};

pub const BuildCounters = struct {
    targets: usize = 0,
    actions: usize = 0,
    actions_executed: usize = 0,
    action_cache_hits: usize = 0,
    actions_incompatible: usize = 0,
    files_ingested: usize = 0,
    files_hashed: usize = 0,
    rule_compile_hits: usize = 0,
    rule_compile_misses: usize = 0,
    rule_compile_remote_hits: usize = 0,
    rule_eval_hits: usize = 0,
    rule_eval_misses: usize = 0,
    module_compiles: usize = 0,
    module_loads: usize = 0,
    remote_cache_hits: usize = 0,
    remote_cache_uploads: usize = 0,
    remote_blobs_downloaded: usize = 0,
    remote_blobs_uploaded: usize = 0,
    label_plugins_built: usize = 0,
    actions_repeated: usize = 0,
};

pub const BuildPhases = struct {
    load_graph: i96 = 0,
    analysis: i96 = 0,
    ingest_srcs: i96 = 0,
    depset_files: i96 = 0,
    rule_compile: i96 = 0,
    rule_eval: i96 = 0,
    externals: i96 = 0,
    execute: i96 = 0,
};

pub const QueryCounters = struct {
    targets: usize = 0,
    packages_indexed: usize = 0,
    universe_targets: usize = 0,
    packages_loaded: usize = 0,
    rule_declarations_read: usize = 0,
};

pub const QueryPhases = struct {
    select: i96 = 0,
};

pub const SyncCounters = struct {
    build: BuildCounters = .{},
    plugins: usize = 0,
    source_files: usize = 0,
    packages: usize = 0,
    build_files_changed: usize = 0,
    changes: usize = 0,
};

pub const SyncPhases = struct {
    build: BuildPhases = .{},
    walk: i96 = 0,
    build_plugins: i96 = 0,
    load_plugins: i96 = 0,
    resolve: i96 = 0,
    read_sources: i96 = 0,
    plan: i96 = 0,
    write: i96 = 0,
};

pub fn ms(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

pub fn peakRssBytes() u64 {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return 0;
    const usage = std.posix.getrusage(std.posix.rusage.SELF);
    const maxrss: u64 = @intCast(@max(usage.maxrss, 0));
    return if (builtin.os.tag.isDarwin()) maxrss else maxrss * 1024;
}

pub fn writeBuildLine(w: *Io.Writer, phases: BuildPhases, c: BuildCounters, peak_rss: u64, execution_platform: ?Platform) !void {
    try w.writeAll("sindri-profile:");
    try writeBuildFields(w, phases, c);
    try w.print(" peak_rss_mib={d:.1}", .{mib(peak_rss)});
    if (execution_platform) |p| try w.print(" execution_platform={s}-{s}", .{ p.os, p.arch });
    try w.writeByte('\n');
    try w.flush();
}

fn writeBuildFields(w: *Io.Writer, phases: BuildPhases, c: BuildCounters) !void {
    try w.print(
        " targets={d} actions={d} load_graph_ms={d:.1} analysis_ms={d:.1} ingest_srcs_ms={d:.1} depset_files_ms={d:.1} rule_compile_ms={d:.1} rule_eval_ms={d:.1} externals_ms={d:.1} execute_ms={d:.1} compile_hits={d} compile_misses={d} compile_remote_hits={d} eval_hits={d} eval_misses={d} module_compiles={d} module_loads={d} executed={d} action_cache_hits={d} files_ingested={d} files_hashed={d} remote_cache_hits={d} remote_cache_uploads={d} remote_blobs_downloaded={d} remote_blobs_uploaded={d} label_plugins_built={d} actions_repeated={d}",
        .{
            c.targets,                  c.actions,               ms(phases.load_graph),   ms(phases.analysis),
            ms(phases.ingest_srcs),     ms(phases.depset_files), ms(phases.rule_compile), ms(phases.rule_eval),
            ms(phases.externals),       ms(phases.execute),      c.rule_compile_hits,     c.rule_compile_misses,
            c.rule_compile_remote_hits, c.rule_eval_hits,        c.rule_eval_misses,      c.module_compiles,
            c.module_loads,             c.actions_executed,      c.action_cache_hits,     c.files_ingested,
            c.files_hashed,             c.remote_cache_hits,     c.remote_cache_uploads,  c.remote_blobs_downloaded,
            c.remote_blobs_uploaded,    c.label_plugins_built,   c.actions_repeated,
        },
    );
}

pub fn writeSyncLine(w: *Io.Writer, phases: SyncPhases, c: SyncCounters, peak_rss: u64) !void {
    try w.writeAll("sindri-profile:");
    try writeBuildFields(w, phases.build, c.build);
    try w.print(
        " plugins={d} source_files={d} packages={d} build_files_changed={d} changes={d} walk_ms={d:.1} build_plugins_ms={d:.1} load_plugins_ms={d:.1} resolve_ms={d:.1} read_sources_ms={d:.1} plan_ms={d:.1} write_ms={d:.1} peak_rss_mib={d:.1}\n",
        .{
            c.plugins,          c.source_files,          c.packages,               c.build_files_changed,
            c.changes,          ms(phases.walk),         ms(phases.build_plugins), ms(phases.load_plugins),
            ms(phases.resolve), ms(phases.read_sources), ms(phases.plan),          ms(phases.write),
            mib(peak_rss),
        },
    );
    try w.flush();
}

pub fn writeQueryLine(w: *Io.Writer, phases: QueryPhases, c: QueryCounters, peak_rss: u64) !void {
    try w.print(
        "sindri-profile: targets={d} packages_indexed={d} universe_targets={d} packages_loaded={d} rule_declarations_read={d} select_ms={d:.1} peak_rss_mib={d:.1}\n",
        .{ c.targets, c.packages_indexed, c.universe_targets, c.packages_loaded, c.rule_declarations_read, ms(phases.select), mib(peak_rss) },
    );
    try w.flush();
}

pub fn writeJson(w: *Io.Writer, command: []const u8, execution_platform: ?Platform, counters: anytype, phases: anytype, peak_rss: u64) !void {
    var s: std.json.Stringify = .{ .writer = w };
    try s.beginObject();
    try s.objectField("version");
    try s.write(json_version);
    try s.objectField("command");
    try s.write(command);
    if (execution_platform) |p| {
        try s.objectField("execution_platform");
        try s.write(p);
    }
    try s.objectField("counters");
    try s.beginObject();
    try writeCounterFields(&s, counters);
    try s.endObject();
    try s.objectField("phases_ms");
    try s.beginObject();
    try writePhaseFields(&s, phases);
    try s.endObject();
    try s.objectField("peak_rss_bytes");
    try s.write(peak_rss);
    try s.endObject();
    try w.writeByte('\n');
    try w.flush();
}

fn writeCounterFields(s: *std.json.Stringify, counters: anytype) !void {
    inline for (@typeInfo(@TypeOf(counters)).@"struct".field_names) |name| {
        if (@typeInfo(@TypeOf(@field(counters, name))) == .@"struct") {
            try writeCounterFields(s, @field(counters, name));
        } else {
            try s.objectField(name);
            try s.write(@field(counters, name));
        }
    }
}

fn writePhaseFields(s: *std.json.Stringify, phases: anytype) !void {
    inline for (@typeInfo(@TypeOf(phases)).@"struct".field_names) |name| {
        if (@typeInfo(@TypeOf(@field(phases, name))) == .@"struct") {
            try writePhaseFields(s, @field(phases, name));
        } else {
            try s.objectField(name);
            try s.write(@round(ms(@field(phases, name)) * 1000) / 1000);
        }
    }
}

pub fn emit(sink: Sink, counters: anytype, phases: anytype) !void {
    if (sink.capture) |c| if (@TypeOf(counters) == BuildCounters) {
        c.* = .{ .counters = counters, .phases = phases };
    };
    if (sink.line == null and sink.json == null) return;
    const peak = peakRssBytes();
    if (sink.line) |w| switch (@TypeOf(counters)) {
        BuildCounters => try writeBuildLine(w, phases, counters, peak, sink.execution_platform),
        QueryCounters => try writeQueryLine(w, phases, counters, peak),
        SyncCounters => try writeSyncLine(w, phases, counters, peak),
        else => @compileError("unsupported profile counters"),
    };
    if (sink.json) |w| try writeJson(w, sink.command, sink.execution_platform, counters, phases, peak);
}

fn mib(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1024 * 1024);
}

test "writeJson emits every counter and phase under stable keys" {
    const gpa = std.testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try writeJson(&out.writer, "build", .{ .os = "linux", .arch = "aarch64" }, BuildCounters{ .targets = 3, .actions_executed = 2, .files_hashed = 1 }, BuildPhases{ .analysis = 1_500_000 }, 4096);

    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.written(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, json_version), root.get("version").?.integer);
    try std.testing.expectEqualStrings("build", root.get("command").?.string);
    const plat = root.get("execution_platform").?.object;
    try std.testing.expectEqualStrings("linux", plat.get("os").?.string);
    try std.testing.expectEqualStrings("aarch64", plat.get("arch").?.string);
    try std.testing.expectEqual(@as(i64, 4096), root.get("peak_rss_bytes").?.integer);

    const counters = root.get("counters").?.object;
    inline for (@typeInfo(BuildCounters).@"struct".field_names) |name| try std.testing.expect(counters.get(name).? == .integer);
    try std.testing.expectEqual(@as(i64, 2), counters.get("actions_executed").?.integer);

    const phases = root.get("phases_ms").?.object;
    inline for (@typeInfo(BuildPhases).@"struct".field_names) |name| try std.testing.expect(phases.contains(name));
    try std.testing.expectEqual(@as(f64, 1.5), phases.get("analysis").?.float);
}

test "the build line ends with the execution platform when it is known" {
    const gpa = std.testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try writeBuildLine(&out.writer, .{}, .{}, 0, .{ .os = "linux", .arch = "aarch64" });
    try std.testing.expect(std.mem.endsWith(u8, out.written(), " peak_rss_mib=0.0 execution_platform=linux-aarch64\n"));
    out.clearRetainingCapacity();
    try writeBuildLine(&out.writer, .{}, .{}, 0, null);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), " peak_rss_mib=0.0\n"));
}

test "writeJson leaves execution_platform out when it is unknown" {
    const gpa = std.testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try writeJson(&out.writer, "query", null, QueryCounters{}, QueryPhases{}, 0);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.written(), .{});
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.object.contains("execution_platform"));
}

test "peakRssBytes reports this process's resident memory in bytes" {
    if (builtin.os.tag != .linux and !builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const touched = 64 * 1024 * 1024;
    const buf = try std.heap.page_allocator.alloc(u8, touched);
    defer std.heap.page_allocator.free(buf);
    @memset(buf, 0xa5);
    std.mem.doNotOptimizeAway(buf.ptr);
    const peak = peakRssBytes();
    try std.testing.expect(peak >= touched);
    try std.testing.expect(peak < 16 * 1024 * 1024 * 1024);
}

test "a capturing sink keeps a build's counters and phases and writes nothing" {
    var captured: Capture = .{};
    const sink: Sink = .{ .capture = &captured };
    try std.testing.expect(sink.enabled());
    try emit(sink, BuildCounters{ .actions = 7, .remote_cache_hits = 5 }, BuildPhases{ .execute = 9 });
    try std.testing.expectEqual(7, captured.counters.actions);
    try std.testing.expectEqual(5, captured.counters.remote_cache_hits);
    try std.testing.expectEqual(9, captured.phases.execute);
}
