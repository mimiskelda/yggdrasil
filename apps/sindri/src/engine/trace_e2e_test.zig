const std = @import("std");
const Io = std.Io;
const select_mod = @import("../loader/select.zig");
const pipeline = @import("pipeline.zig");
const trace_mod = @import("trace.zig");
const wat_fixture = @import("../rule_host/wat_fixture.zig");

fn writeWorkspace(io: Io, dir: Io.Dir) !void {
    try dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"trace\"\nrules_dir \"rules\"\n" });
    try wat_fixture.writeStubRules(io, dir, "rules");
    try dir.createDirPath(io, "base");
    try dir.createDirPath(io, "top");
    try dir.writeFile(io, .{ .sub_path = "base/src.txt", .data = "base" });
    try dir.writeFile(io, .{ .sub_path = "top/src.txt", .data = "top" });
    try dir.writeFile(io, .{ .sub_path = "base/BUILD.kdl", .data =
        \\genrule "gen" {
        \\    srcs "src.txt"
        \\    outs "gen.out"
        \\    cmd "cksum base/src.txt > base/gen.out"
        \\}
        \\
    });
    try dir.writeFile(io, .{ .sub_path = "top/BUILD.kdl", .data =
        \\genrule "gen" {
        \\    srcs "src.txt"
        \\    outs "gen.out"
        \\    deps "//base:gen"
        \\    cmd "cat top/src.txt base/gen.out | cksum > top/gen.out"
        \\}
        \\
    });
}

const Span = struct {
    name: []const u8,
    cat: []const u8,
    ts: f64,
    dur: f64,
    target: ?[]const u8,
    cache: ?[]const u8,
    has_times: bool,
};

const Parsed = struct {
    json: std.json.Parsed(std.json.Value),
    spans: []Span,

    fn deinit(self: *Parsed, gpa: std.mem.Allocator) void {
        gpa.free(self.spans);
        self.json.deinit();
    }

    fn find(self: *const Parsed, cat: []const u8, name: []const u8) ?Span {
        for (self.spans) |s| {
            if (std.mem.eql(u8, s.cat, cat) and std.mem.eql(u8, s.name, name)) return s;
        }
        return null;
    }

    fn count(self: *const Parsed, cat: []const u8) usize {
        var n: usize = 0;
        for (self.spans) |s| n += @intFromBool(std.mem.eql(u8, s.cat, cat));
        return n;
    }
};

fn tracedBuild(io: Io, gpa: std.mem.Allocator, root: []const u8) !Parsed {
    var cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var warn: Io.Writer.Allocating = .init(gpa);
    defer warn.deinit();

    var trace: trace_mod.Trace = .init(gpa, trace_mod.now(io), "build");
    defer trace.deinit();
    var summary = try pipeline.buildTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{"//top:gen"},
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .max_jobs = 2,
        .warn_writer = &warn.writer,
        .trace = &trace,
    });
    summary.deinit();

    return parseTrace(gpa, &trace);
}

fn parseTrace(gpa: std.mem.Allocator, trace: *const trace_mod.Trace) !Parsed {
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try trace.writeJson(gpa, &out.writer);

    const json = try std.json.parseFromSlice(std.json.Value, gpa, out.written(), .{});
    errdefer json.deinit();
    var spans: std.ArrayList(Span) = .empty;
    errdefer spans.deinit(gpa);
    for (json.value.object.get("traceEvents").?.array.items) |e| {
        const obj = e.object;
        const ph = obj.get("ph").?.string;
        try std.testing.expect(obj.get("pid") != null and obj.get("tid") != null);
        if (std.mem.eql(u8, ph, "M")) continue;
        try std.testing.expectEqualStrings("X", ph);
        const args = obj.get("args").?.object;
        try spans.append(gpa, .{
            .name = obj.get("name").?.string,
            .cat = obj.get("cat").?.string,
            .ts = trace_mod.number(obj.get("ts").?),
            .dur = trace_mod.number(obj.get("dur").?),
            .target = if (args.get("target")) |t| t.string else null,
            .cache = if (args.get("cache")) |c| c.string else null,
            .has_times = args.get("queue_ms") != null and args.get("run_ms") != null,
        });
    }
    return .{ .json = json, .spans = try spans.toOwnedSlice(gpa) };
}

fn expectWithin(inner: Span, outer: Span) !void {
    try std.testing.expect(inner.ts >= outer.ts);
    try std.testing.expect(inner.ts + inner.dur <= outer.ts + outer.dur + 0.001);
}

test "--trace of a build has phase, target and action spans with cache outcomes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try writeWorkspace(io, tmp.dir);

    var cold = try tracedBuild(io, gpa, root);
    defer cold.deinit(gpa);
    for (cold.spans) |s| try std.testing.expect(s.ts >= 0 and s.dur >= 0);

    const load_graph = cold.find("phase", "load_graph").?;
    const analysis = cold.find("phase", "analysis").?;
    const execute = cold.find("phase", "execute").?;
    _ = cold.find("phase", "materialize").?;
    try std.testing.expect(load_graph.ts <= analysis.ts and analysis.ts <= execute.ts);

    for ([_][]const u8{ "//base:gen", "//top:gen" }) |label| {
        const target = cold.find("target", label).?;
        try expectWithin(target, analysis);
        for ([_][]const u8{ "ingest_srcs", "depset_files", "rule_compile", "rule_eval", "externals" }) |sub| {
            var found = false;
            for (cold.spans) |s| {
                if (!std.mem.eql(u8, s.name, sub) or !std.mem.eql(u8, s.target.?, label)) continue;
                try expectWithin(s, target);
                found = true;
            }
            try std.testing.expect(found);
        }
    }

    try std.testing.expectEqual(@as(usize, 2), cold.count("action"));
    const base_action = cold.find("action", "//base:gen#0").?;
    const top_action = cold.find("action", "//top:gen#0").?;
    for ([_]Span{ base_action, top_action }) |a| {
        try expectWithin(a, execute);
        try std.testing.expectEqualStrings("miss", a.cache.?);
        try std.testing.expect(a.has_times);
    }
    try std.testing.expectEqualStrings("//top:gen", top_action.target.?);
    try std.testing.expect(top_action.ts >= base_action.ts + base_action.dur);

    var warm = try tracedBuild(io, gpa, root);
    defer warm.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), warm.count("action"));
    try std.testing.expectEqualStrings("hit", warm.find("action", "//base:gen#0").?.cache.?);
    try std.testing.expectEqualStrings("hit", warm.find("action", "//top:gen#0").?.cache.?);
}

test "--trace of a failed build keeps the execute phase and the failed action's span" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"trace\"\nrules_dir \"rules\"\n" });
    try wat_fixture.writeStubRules(io, tmp.dir, "rules");
    try tmp.dir.createDirPath(io, "bad");
    try tmp.dir.writeFile(io, .{ .sub_path = "bad/src.txt", .data = "bad" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bad/BUILD.kdl", .data =
        \\genrule "gen" {
        \\    srcs "src.txt"
        \\    outs "gen.out"
        \\    cmd "exit 3"
        \\}
        \\
    });

    var cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var warn: Io.Writer.Allocating = .init(gpa);
    defer warn.deinit();
    var trace: trace_mod.Trace = .init(gpa, trace_mod.now(io), "build");
    defer trace.deinit();
    try std.testing.expectError(error.ActionFailed, pipeline.buildTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{"//bad:gen"},
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .max_jobs = 1,
        .warn_writer = &warn.writer,
        .trace = &trace,
    }));

    var parsed = try parseTrace(gpa, &trace);
    defer parsed.deinit(gpa);
    const execute = parsed.find("phase", "execute").?;
    const failed = parsed.find("action", "//bad:gen#0").?;
    try expectWithin(failed, execute);
    try std.testing.expectEqualStrings("//bad:gen", failed.target.?);
    try std.testing.expect(failed.cache == null);
    try std.testing.expect(failed.has_times);
    try std.testing.expect(parsed.find("phase", "materialize") == null);
}

test "--trace of a run has a span per entrypoint after the build phases" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"trace\"\nrules_dir \"rules\"\n" });
    try wat_fixture.writeStubRules(io, tmp.dir, "rules");
    try tmp.dir.createDirPath(io, "r");
    try tmp.dir.writeFile(io, .{ .sub_path = "r/run.sh", .data = "echo ran\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "r/BUILD.kdl", .data =
        \\stack_run "run" {
        \\    srcs "run.sh"
        \\    entrypoint "/bin/sh" "r/run.sh"
        \\    pass_through_env "PATH" "HOME"
        \\}
        \\
    });

    var cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var warn: Io.Writer.Allocating = .init(gpa);
    defer warn.deinit();
    var host_env = std.process.Environ.Map.init(gpa);
    defer host_env.deinit();
    var trace: trace_mod.Trace = .init(gpa, trace_mod.now(io), "run");
    defer trace.deinit();
    var summary = try pipeline.runTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{"//r:run"},
        .config = &cfg,
        .host_env = &host_env,
        .rule_compiler = compiler.compiler(),
        .warn_writer = &warn.writer,
        .capture_output = true,
        .trace = &trace,
    });
    defer summary.deinit();
    try std.testing.expectEqual(@as(i32, 0), summary.exit_code);

    var parsed = try parseTrace(gpa, &trace);
    defer parsed.deinit(gpa);
    const run = parsed.find("run", "//r:run").?;
    try std.testing.expectEqualStrings("//r:run", run.target.?);
    try std.testing.expect(run.ts >= parsed.find("phase", "execute").?.ts);
}
