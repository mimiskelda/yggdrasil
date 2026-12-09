const std = @import("std");
const Io = std.Io;
const select_mod = @import("../loader/select.zig");
const pipeline = @import("pipeline.zig");
const build_events = @import("build_events.zig");
const wat_fixture = @import("../rule_host/wat_fixture.zig");

const check_providers = "{\"name\":\"CheckInfo\",\"fields\":[]}";
const workspace_providers = check_providers ++ ",{\"name\":\"WorkspaceInfo\",\"fields\":[]}";

fn withProviders(comptime extra: []const u8) []const u8 {
    const tail = "]}";
    const t = wat_fixture.stack_run_template;
    return t[0 .. t.len - tail.len] ++ "," ++ extra ++ tail;
}

const Step = struct { name: []const u8, rule: []const u8, attrs: []const u8 = "", script: []const u8 };

fn writeWorkspace(io: Io, dir: Io.Dir, comptime steps: []const Step) !void {
    try dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"checks\"\nrules_dir \"rules\"\n" });
    try wat_fixture.writeStubRules(io, dir, "rules");
    try dir.writeFile(io, .{ .sub_path = "rules/check_run.zig", .data = comptime wat_fixture.declared("\"DefaultInfo\", \"CheckInfo\"", withProviders(check_providers)) });
    try dir.writeFile(io, .{ .sub_path = "rules/workspace_check.zig", .data = comptime wat_fixture.declared("\"DefaultInfo\", \"CheckInfo\", \"WorkspaceInfo\"", withProviders(workspace_providers)) });
    try dir.createDirPath(io, "c");
    comptime var build: []const u8 = "";
    inline for (steps) |s| {
        try dir.writeFile(io, .{ .sub_path = "c/" ++ s.name ++ ".sh", .data = "W=\"$SINDRI_WORKSPACE_ROOT\"\n" ++ s.script ++ "\n" });
        build = build ++ s.rule ++ " \"" ++ s.name ++ "\" {\n    srcs \"" ++ s.name ++ ".sh\"\n" ++ s.attrs ++
            "    entrypoint \"/bin/sh\" \"c/" ++ s.name ++ ".sh\"\n    pass_through_env \"PATH\" \"HOME\"\n}\n";
    }
    try dir.writeFile(io, .{ .sub_path = "c/BUILD.kdl", .data = build });
}

fn waitFor(comptime file: []const u8) []const u8 {
    return "i=0; while [ ! -e \"$W/" ++ file ++ "\" ]; do sleep 0.05; i=$((i+1)); [ $i -lt 200 ] || exit 9; done";
}

const Fixture = struct {
    gpa: std.mem.Allocator,
    io: Io,
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    cfg: select_mod.BuildConfig,
    compiler: wat_fixture.TemplateCompiler = .{},
    host_env: std.process.Environ.Map,
    warn: Io.Writer.Allocating,
    out: Io.Writer.Allocating,
    diag: pipeline.Diagnostic,
    events: ?*build_events.Log = null,
    step_output: ?[2]Io.File = null,

    fn init(self: *Fixture, comptime steps: []const Step) !void {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        self.* = .{
            .gpa = gpa,
            .io = io,
            .tmp = std.testing.tmpDir(.{ .iterate = true }),
            .root = undefined,
            .cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64"),
            .host_env = std.process.Environ.Map.init(gpa),
            .warn = .init(gpa),
            .out = .init(gpa),
            .diag = pipeline.Diagnostic.init(gpa),
        };
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        try self.host_env.put("PATH", "/usr/bin:/bin");
        try writeWorkspace(io, self.tmp.dir, steps);
    }

    fn deinit(self: *Fixture) void {
        self.diag.deinit();
        self.out.deinit();
        self.warn.deinit();
        self.host_env.deinit();
        self.cfg.deinit();
        self.gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn run(self: *Fixture, labels: []const []const u8, jobs: usize, keep_going: bool) !pipeline.RunSummary {
        return pipeline.runTarget(self.io, self.gpa, .{
            .workspace_root = self.root,
            .target_labels = labels,
            .config = &self.cfg,
            .host_env = &self.host_env,
            .rule_compiler = self.compiler.compiler(),
            .diagnostic = &self.diag,
            .warn_writer = &self.warn.writer,
            .run_output = &self.out.writer,
            .max_jobs = jobs,
            .keep_going = keep_going,
            .build_events = self.events,
            .step_output = self.step_output,
        });
    }

    fn log(self: *Fixture) ![]u8 {
        return self.tmp.dir.readFileAlloc(self.io, "run.log", self.gpa, .limited(4096)) catch |err| switch (err) {
            error.FileNotFound => self.gpa.dupe(u8, ""),
            else => err,
        };
    }
};

test "check run steps run at the same time and each prints its output whole when it finishes" {
    var fx: Fixture = undefined;
    try fx.init(&.{
        .{ .name = "a", .rule = "check_run", .script = "echo a-start; touch \"$W/a.ready\"; " ++ waitFor("b.ready") ++ "; echo a-err >&2" },
        .{ .name = "b", .rule = "check_run", .script = "echo b-start; touch \"$W/b.ready\"; " ++ waitFor("a.ready") ++ "; echo b-err >&2" },
    });
    defer fx.deinit();

    var sum = try fx.run(&.{ "//c:a", "//c:b" }, 4, false);
    defer sum.deinit();
    try std.testing.expectEqual(@as(i32, 0), sum.exit_code);
    try std.testing.expectEqual(@as(usize, 2), sum.results.len);
    try std.testing.expectEqualStrings("//c:a", sum.results[0].label);
    try std.testing.expectEqualStrings("//c:b", sum.results[1].label);
    const out = fx.out.written();
    try std.testing.expect(std.mem.find(u8, out, "From //c:a:\na-start\na-err\n") != null);
    try std.testing.expect(std.mem.find(u8, out, "From //c:b:\nb-start\nb-err\n") != null);
}

test "checks whose rule declares WorkspaceInfo run one at a time, alongside the other checks" {
    var fx: Fixture = undefined;
    const exclusive = "mkdir \"$W/lock\" || exit 8; sleep 0.3; rmdir \"$W/lock\"";
    try fx.init(&.{
        .{ .name = "w1", .rule = "workspace_check", .script = exclusive },
        .{ .name = "w2", .rule = "workspace_check", .script = exclusive },
        .{ .name = "w3", .rule = "workspace_check", .script = exclusive },
        .{ .name = "other", .rule = "check_run", .script = waitFor("lock") },
    });
    defer fx.deinit();

    var sum = try fx.run(&.{ "//c:w1", "//c:w2", "//c:w3", "//c:other" }, 4, true);
    defer sum.deinit();
    try std.testing.expectEqual(@as(i32, 0), sum.exit_code);
    try std.testing.expectEqual(@as(usize, 4), sum.results.len);
}

test "without --keep-going a failed check starts no further check and its exit code is the run's" {
    var fx: Fixture = undefined;
    try fx.init(&.{
        .{ .name = "fail", .rule = "check_run", .script = "echo fail >> \"$W/run.log\"; exit 5" },
        .{ .name = "next", .rule = "check_run", .script = "echo next >> \"$W/run.log\"" },
    });
    defer fx.deinit();

    var sum = try fx.run(&.{ "//c:fail", "//c:next" }, 1, false);
    defer sum.deinit();
    try std.testing.expectEqual(@as(i32, 5), sum.exit_code);
    const log = try fx.log();
    defer fx.gpa.free(log);
    try std.testing.expectEqualStrings("fail\n", log);
}

test "without --keep-going the first failed check in run order decides the exit code, not the first to fail" {
    var fx: Fixture = undefined;
    try fx.init(&.{
        .{ .name = "a_slow", .rule = "check_run", .script = "sleep 0.5; exit 5" },
        .{ .name = "b_fast", .rule = "check_run", .script = "exit 7" },
        .{ .name = "c_never", .rule = "check_run", .script = "echo never >> \"$W/run.log\"" },
    });
    defer fx.deinit();

    var sum = try fx.run(&.{ "//c:a_slow", "//c:b_fast", "//c:c_never" }, 2, false);
    defer sum.deinit();
    try std.testing.expectEqual(@as(i32, 5), sum.exit_code);
    const log = try fx.log();
    defer fx.gpa.free(log);
    try std.testing.expectEqualStrings("", log);
}

test "with --keep-going every check runs and the summary names the failed ones" {
    var fx: Fixture = undefined;
    try fx.init(&.{
        .{ .name = "fail", .rule = "check_run", .script = "echo fail >> \"$W/run.log\"; exit 5" },
        .{ .name = "next", .rule = "check_run", .script = "echo next >> \"$W/run.log\"" },
        .{ .name = "slow", .rule = "check_run", .attrs = "    timeout \"1s\"\n", .script = "sleep 10" },
    });
    defer fx.deinit();

    var sum = try fx.run(&.{ "//c:fail", "//c:next", "//c:slow" }, 1, true);
    defer sum.deinit();
    try std.testing.expectEqual(@as(i32, 5), sum.exit_code);
    const log = try fx.log();
    defer fx.gpa.free(log);
    try std.testing.expectEqualStrings("fail\nnext\n", log);
    const msg = fx.diag.get().?;
    try std.testing.expect(std.mem.find(u8, msg, "run failed:    //c:fail (exit code 5)") != null);
    try std.testing.expect(std.mem.find(u8, msg, "run failed:    //c:slow") != null);
}

test "without --keep-going a timed-out check fails the run after the checks running beside it finish" {
    var fx: Fixture = undefined;
    try fx.init(&.{
        .{ .name = "hang", .rule = "check_run", .attrs = "    timeout \"1s\"\n", .script = "sleep 10" },
        .{ .name = "beside", .rule = "check_run", .script = "sleep 1.5; echo beside >> \"$W/run.log\"" },
    });
    defer fx.deinit();

    try std.testing.expectError(error.RunTimedOut, fx.run(&.{ "//c:hang", "//c:beside" }, 4, false));
    try std.testing.expect(std.mem.startsWith(u8, fx.diag.get().?, "run target //c:hang timed out after 1s"));
    const log = try fx.log();
    defer fx.gpa.free(log);
    try std.testing.expectEqualStrings("beside\n", log);
}

test "a check that depends on another check's target runs after it" {
    var fx: Fixture = undefined;
    try fx.init(&.{
        .{ .name = "early", .rule = "check_run", .script = "sleep 0.2; echo early >> \"$W/run.log\"" },
        .{ .name = "late", .rule = "check_run", .attrs = "    deps \"//c:early\"\n", .script = "echo late >> \"$W/run.log\"" },
        .{ .name = "free", .rule = "check_run", .script = "true" },
    });
    defer fx.deinit();

    var sum = try fx.run(&.{ "//c:late", "//c:free" }, 4, false);
    defer sum.deinit();
    try std.testing.expectEqual(@as(i32, 0), sum.exit_code);
    const log = try fx.log();
    defer fx.gpa.free(log);
    try std.testing.expectEqualStrings("early\nlate\n", log);
}

fn finishedLog(gpa: std.mem.Allocator, stream: []const u8, target: []const u8) !?[]u8 {
    var lines = std.mem.splitScalar(u8, stream, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        if (!std.mem.eql(u8, obj.get("event").?.string, "run_step_finished")) continue;
        if (!std.mem.eql(u8, obj.get("target").?.string, target)) continue;
        return switch (obj.get("log").?) {
            .string => |path| try gpa.dupe(u8, path),
            else => null,
        };
    }
    return error.NoRunStepFinished;
}

test "with a build event log a failed check in a batch saves its output and reports it in run_step_finished" {
    var fx: Fixture = undefined;
    try fx.init(&.{
        .{ .name = "bad", .rule = "check_run", .script = "echo bad-out; echo bad-err >&2; exit 3" },
        .{ .name = "good", .rule = "check_run", .script = "echo good-out" },
    });
    defer fx.deinit();
    var stream: Io.Writer.Allocating = .init(fx.gpa);
    defer stream.deinit();
    var log: build_events.Log = .init(fx.io, fx.gpa, 0, &stream.writer);
    defer log.deinit();
    log.start();
    fx.events = &log;

    var sum = try fx.run(&.{ "//c:bad", "//c:good" }, 4, true);
    defer sum.deinit();
    try log.finish();
    try std.testing.expectEqual(@as(i32, 3), sum.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, fx.out.written(), "From //c:bad:\nbad-out\nbad-err\n") != null);

    const bad = (try finishedLog(fx.gpa, stream.written(), "//c:bad")).?;
    defer fx.gpa.free(bad);
    try std.testing.expect(std.mem.startsWith(u8, bad, fx.root));
    const saved = try Io.Dir.cwd().readFileAlloc(fx.io, bad, fx.gpa, .limited(4096));
    defer fx.gpa.free(saved);
    try std.testing.expectEqualStrings("bad-out\nbad-err\n", saved);
    try std.testing.expectEqual(@as(?[]u8, null), try finishedLog(fx.gpa, stream.written(), "//c:good"));
}

test "with a build event log a run step with the terminal copies its output there and keeps it in a log only when it fails" {
    var fx: Fixture = undefined;
    try fx.init(&.{
        .{ .name = "bad", .rule = "check_run", .script = "echo bad-out; echo bad-err >&2; exit 3" },
        .{ .name = "good", .rule = "check_run", .script = "echo good-out" },
    });
    defer fx.deinit();
    const out = try fx.tmp.dir.createFile(fx.io, "terminal-out", .{ .read = true });
    defer out.close(fx.io);
    const err = try fx.tmp.dir.createFile(fx.io, "terminal-err", .{ .read = true });
    defer err.close(fx.io);
    fx.step_output = .{ out, err };
    var stream: Io.Writer.Allocating = .init(fx.gpa);
    defer stream.deinit();
    var log: build_events.Log = .init(fx.io, fx.gpa, 0, &stream.writer);
    defer log.deinit();
    log.start();
    fx.events = &log;

    for ([_][]const u8{ "//c:bad", "//c:good" }) |label| {
        var sum = try fx.run(&.{label}, 4, true);
        sum.deinit();
    }
    try log.finish();

    const out_text = try fx.tmp.dir.readFileAlloc(fx.io, "terminal-out", fx.gpa, .limited(4096));
    defer fx.gpa.free(out_text);
    try std.testing.expectEqualStrings("bad-out\ngood-out\n", out_text);
    const err_text = try fx.tmp.dir.readFileAlloc(fx.io, "terminal-err", fx.gpa, .limited(4096));
    defer fx.gpa.free(err_text);
    try std.testing.expectEqualStrings("bad-err\n", err_text);
    try std.testing.expectEqualStrings("", fx.out.written());

    const bad = (try finishedLog(fx.gpa, stream.written(), "//c:bad")).?;
    defer fx.gpa.free(bad);
    const saved = try Io.Dir.cwd().readFileAlloc(fx.io, bad, fx.gpa, .limited(4096));
    defer fx.gpa.free(saved);
    try std.testing.expectEqual(@as(usize, 16), saved.len);
    try std.testing.expect(std.mem.indexOf(u8, saved, "bad-out\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved, "bad-err\n") != null);
    try std.testing.expectEqual(@as(?[]u8, null), try finishedLog(fx.gpa, stream.written(), "//c:good"));
    var logs = try fx.tmp.dir.openDir(fx.io, ".sindri/logs", .{ .iterate = true });
    defer logs.close(fx.io);
    var it = logs.iterate();
    var names: usize = 0;
    while (try it.next(fx.io)) |_| names += 1;
    try std.testing.expectEqual(@as(usize, 1), names);
}

test "without a build event log a run step with the terminal saves no log" {
    var fx: Fixture = undefined;
    try fx.init(&.{.{ .name = "bad", .rule = "check_run", .script = "exit 3" }});
    defer fx.deinit();

    var sum = try fx.run(&.{"//c:bad"}, 4, true);
    defer sum.deinit();
    try std.testing.expectEqual(@as(i32, 3), sum.exit_code);
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.access(fx.io, ".sindri/logs/c+bad=run.log", .{}));
}
