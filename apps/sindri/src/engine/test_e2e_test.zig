const std = @import("std");
const Io = std.Io;
const select_mod = @import("../loader/select.zig");
const pipeline = @import("pipeline.zig");
const test_report = @import("test_report.zig");
const wat_fixture = @import("../rule_host/wat_fixture.zig");
const build_events = @import("build_events.zig");

const test_info = ",{\"name\":\"TestInfo\",\"fields\":[]}]}";

fn withTestInfo(comptime template: []const u8) []const u8 {
    return template[0 .. template.len - 2] ++ test_info;
}

fn writeWorkspace(io: Io, dir: Io.Dir) !void {
    try dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"tests\"\nrules_dir \"rules\"\n" });
    try wat_fixture.writeStubRules(io, dir, "rules");
    try dir.writeFile(io, .{ .sub_path = "rules/test_genrule.zig", .data = comptime wat_fixture.declared("\"DefaultInfo\", \"TestInfo\"", withTestInfo(wat_fixture.genrule_template)) });
    try dir.writeFile(io, .{ .sub_path = "rules/test_run.zig", .data = comptime wat_fixture.declared("\"DefaultInfo\", \"TestInfo\"", withTestInfo(wat_fixture.stack_run_template)) });
    inline for (.{ "lib", "t", "r" }) |pkg| {
        try dir.createDirPath(io, pkg);
        try dir.writeFile(io, .{ .sub_path = pkg ++ "/src.txt", .data = pkg });
    }
    try dir.writeFile(io, .{ .sub_path = "lib/BUILD.kdl", .data = comptime genrule("gen", "", "echo gen > lib/gen.out") ++ genrule("bad", "", "exit 4") });
    try dir.writeFile(io, .{ .sub_path = "r/BUILD.kdl", .data = comptime run("stack_run", "exe", "", "true") ++ run("stack_run", "bad_exe", "", "echo exe-broke; exit 2") });
    try dir.writeFile(io, .{ .sub_path = "t/BUILD.kdl", .data = comptime "test_" ++ genrule("pass", "    deps \"//lib:gen\"\n", "cat lib/gen.out > t/pass.out") ++
        "test_" ++ genrule("broken", "", "echo test-broke >&2; exit 5") ++
        "test_" ++ genrule("slow", "    timeout \"1s\"\n", "sleep 10") ++
        "test_" ++ genrule("skipped", "    deps \"//lib:bad\"\n", "true") ++
        genrule("check", "", "exit 9") ++
        run("test_run", "smoke", "", "echo smoke-out; echo smoke-err >&2; exit 3") ++
        run("test_run", "hang", "    timeout \"1s\"\n", "sleep 10") ++
        run("test_run", "smoke_ok", "    deps \"//r:exe\"\n", "true") ++
        run("test_run", "needs_bad_exe", "    deps \"//r:bad_exe\"\n", "true") });
}

fn genrule(comptime name: []const u8, comptime extra: []const u8, comptime cmd: []const u8) []const u8 {
    return "genrule \"" ++ name ++ "\" {\n    srcs \"src.txt\"\n    outs \"" ++ name ++ ".out\"\n" ++ extra ++
        "    cmd \"" ++ cmd ++ "\"\n}\n";
}

fn run(comptime rule: []const u8, comptime name: []const u8, comptime extra: []const u8, comptime script: []const u8) []const u8 {
    return rule ++ " \"" ++ name ++ "\" {\n    srcs \"src.txt\"\n" ++ extra ++
        "    entrypoint \"/bin/sh\" \"-c\" \"" ++ script ++ "\"\n    pass_through_env \"PATH\" \"HOME\"\n}\n";
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, haystack, needle) != null;
}

test "test runs only the tests, reports each outcome and serves unchanged passes from the cache" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try writeWorkspace(io, tmp.dir);

    var cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var warn: Io.Writer.Allocating = .init(gpa);
    defer warn.deinit();
    var host_env = std.process.Environ.Map.init(gpa);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin");

    const roots: []const []const u8 = &.{
        "//lib:gen", "//r:exe",     "//t:broken", "//t:check", "//t:hang",     "//t:needs_bad_exe",
        "//t:pass",  "//t:skipped", "//t:slow",   "//t:smoke", "//t:smoke_ok",
    };
    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    var sum = try pipeline.runTests(io, gpa, .{
        .workspace_root = root,
        .target_labels = roots,
        .config = &cfg,
        .host_env = &host_env,
        .rule_compiler = compiler.compiler(),
        .diagnostic = &diag,
        .warn_writer = &warn.writer,
    });
    defer sum.deinit();
    try std.testing.expect(sum.failed());

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try test_report.writeSummary(&out.writer, sum.results);
    try std.testing.expectEqualStrings(
        \\//t:broken         FAILED
        \\//t:hang           TIMED OUT
        \\//t:needs_bad_exe  SKIPPED (a dependency failed)
        \\//t:pass           PASSED
        \\//t:skipped        SKIPPED (a dependency failed)
        \\//t:slow           TIMED OUT
        \\//t:smoke          FAILED (exit code 3)
        \\//t:smoke_ok       PASSED
        \\8 tests: 2 passed, 2 failed, 2 timed out, 2 skipped
        \\
    , out.written());

    out.clearRetainingCapacity();
    try test_report.writeFailureLogs(io, &out.writer, sum.results, sum.dependency_failures);
    try std.testing.expectEqualStrings(
        \\error: test //t:hang timed out and was killed with no output
        \\error: test //t:smoke failed (exit code 3); its output:
        \\smoke-out
        \\smoke-err
        \\error: run target //r:bad_exe, which tests depend on, failed (exit code 2); its output:
        \\exe-broke
        \\
    , out.written());

    const msg = diag.get().?;
    try std.testing.expect(contains(msg, "action //lib:bad#0 failed (exit code 4)"));
    try std.testing.expect(contains(msg, "action //t:broken#0 failed (exit code 5)"));
    try std.testing.expect(contains(msg, "test-broke"));
    try std.testing.expect(contains(msg, "action //t:slow#0 failed (timed out after 1s"));
    try std.testing.expect(!contains(msg, "//t:check"));
    try std.testing.expect(!contains(msg, "--keep-going"));

    var diag2 = pipeline.Diagnostic.init(gpa);
    defer diag2.deinit();
    var again = try pipeline.runTests(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{ "//t:pass", "//t:smoke_ok" },
        .config = &cfg,
        .host_env = &host_env,
        .rule_compiler = compiler.compiler(),
        .diagnostic = &diag2,
        .warn_writer = &warn.writer,
    });
    defer again.deinit();
    try std.testing.expect(!again.failed());
    out.clearRetainingCapacity();
    try test_report.writeSummary(&out.writer, again.results);
    try std.testing.expectEqualStrings(
        \\//t:pass      PASSED (cached)
        \\//t:smoke_ok  PASSED
        \\2 tests: 2 passed (1 cached)
        \\
    , out.written());

    var none = try pipeline.runTests(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{ "//lib:gen", "//t:check" },
        .config = &cfg,
        .host_env = &host_env,
        .rule_compiler = compiler.compiler(),
        .warn_writer = &warn.writer,
    });
    defer none.deinit();
    try std.testing.expectEqual(@as(usize, 0), none.results.len);
}

test "test retries a failed test up to its flaky_attempts and reports a later pass as flaky" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try writeWorkspace(io, tmp.dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "WORKSPACE.kdl",
        .data = "workspace \"tests\"\nrules_dir \"rules\"\nflaky_attempts 2 {\n    rule \"test_genrule\" 1\n}\n",
    });
    try tmp.dir.createDirPath(io, "f");
    const counter = "n=$(cat $SINDRI_WORKSPACE_ROOT/count 2>/dev/null || echo 0); n=$((n+1)); echo $n > $SINDRI_WORKSPACE_ROOT/count; echo try-$n; test $n -ge 2";
    try tmp.dir.writeFile(io, .{ .sub_path = "f/BUILD.kdl", .data = comptime run("test_run", "flaky", "", counter) ++
        "test_" ++ genrule("broken", "    flaky_attempts 3\n", "exit 5") ++
        "test_" ++ genrule("once", "", "exit 6") });
    try tmp.dir.writeFile(io, .{ .sub_path = "f/src.txt", .data = "f" });

    var cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var warn: Io.Writer.Allocating = .init(gpa);
    defer warn.deinit();
    var host_env = std.process.Environ.Map.init(gpa);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin");

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    var sum = try pipeline.runTests(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{ "//f:broken", "//f:flaky", "//f:once" },
        .config = &cfg,
        .host_env = &host_env,
        .rule_compiler = compiler.compiler(),
        .diagnostic = &diag,
        .warn_writer = &warn.writer,
    });
    defer sum.deinit();

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try test_report.writeSummary(&out.writer, sum.results);
    try std.testing.expectEqualStrings(
        \\//f:broken  FAILED
        \\//f:flaky   FLAKY (1 failed attempt)
        \\//f:once    FAILED
        \\3 tests: 0 passed, 1 flaky, 2 failed
        \\
    , out.written());

    try std.testing.expectEqual(@as(usize, 2), sum.results[0].failed_attempts.len);
    for (sum.results[0].failed_attempts, 1..) |t, n| {
        const want = try std.fmt.allocPrint(gpa, ".sindri/logs/f+broken=0.attempt-{d}.log", .{n});
        defer gpa.free(want);
        try std.testing.expect(std.mem.endsWith(u8, t.log_path.?, want));
    }
    try std.testing.expect(contains(diag.get().?, ".sindri/logs/f+broken=0.attempt-3.log"));
    try tmp.dir.access(io, ".sindri/logs/f+broken=0.attempt-1.log", .{});
    try tmp.dir.access(io, ".sindri/logs/f+broken=0.attempt-2.log", .{});
    try std.testing.expectEqual(@as(usize, 0), sum.results[2].failed_attempts.len);

    const log = try tmp.dir.readFileAlloc(io, ".sindri/logs/f+flaky=run.attempt-1.log", gpa, .limited(1 << 16));
    defer gpa.free(log);
    try std.testing.expectEqualStrings("test //f:flaky attempt 1 failed (exit code 1); its output:\ntry-1\n", log);

    var once = try pipeline.runTests(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{ "//f:broken", "//f:flaky" },
        .config = &cfg,
        .host_env = &host_env,
        .rule_compiler = compiler.compiler(),
        .warn_writer = &warn.writer,
        .flaky_attempts = 1,
    });
    defer once.deinit();
    try std.testing.expectEqual(@as(usize, 0), once.results[0].failed_attempts.len);
    try std.testing.expectEqual(test_report.Status.passed, once.results[1].status);
}

test "a failed test's output past the spool limit goes to a log on disk and reaches the failure log whole" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try writeWorkspace(io, tmp.dir);
    try tmp.dir.createDirPath(io, "big");
    try tmp.dir.writeFile(io, .{ .sub_path = "big/src.txt", .data = "big" });
    try tmp.dir.writeFile(io, .{ .sub_path = "big/BUILD.kdl", .data = comptime run("test_run", "loud", "", "yes out-line | head -n 30000; echo err-first >&2; yes err-line | head -n 20000 >&2; printf no-newline >&2; exit 7") ++
        run("test_run", "quiet", "", "echo small; exit 8") });

    var cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var warn: Io.Writer.Allocating = .init(gpa);
    defer warn.deinit();
    var host_env = std.process.Environ.Map.init(gpa);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin");

    var sum = try pipeline.runTests(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{ "//big:loud", "//big:quiet" },
        .config = &cfg,
        .host_env = &host_env,
        .rule_compiler = compiler.compiler(),
        .warn_writer = &warn.writer,
    });
    defer sum.deinit();

    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(gpa);
    try want.appendSlice(gpa, "error: test //big:loud failed (exit code 7); its output:\n");
    for (0..30000) |_| try want.appendSlice(gpa, "out-line\n");
    try want.appendSlice(gpa, "err-first\n");
    for (0..20000) |_| try want.appendSlice(gpa, "err-line\n");
    try want.appendSlice(gpa, "no-newline\nerror: test //big:quiet failed (exit code 8); its output:\nsmall\n");

    const loud = sum.results[0].output;
    try std.testing.expect(loud == .saved);
    try std.testing.expect(std.mem.endsWith(u8, loud.saved.path, ".sindri/logs/big+loud=run.log"));
    try std.testing.expectEqualStrings("small\n", sum.results[1].output.bytes);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try test_report.writeFailureLogs(io, &out.writer, sum.results, sum.dependency_failures);
    try std.testing.expectEqualStrings(want.items, out.written());
}

const stops_run_spec = "\"run_spec\":{\"entrypoint\":\x01\"entrypoint\":\x02,\"pass_through_env\":\x01\"pass_through_env\":\x02,\"input_depset\":0,\"stops_without_args\":true}";

fn withRunSpec(comptime template: []const u8, comptime spec: []const u8) []const u8 {
    @setEvalBranchQuota(100_000);
    const at = std.mem.indexOf(u8, template, "\"run_spec\":null").?;
    return template[0..at] ++ spec ++ template[at + "\"run_spec\":null".len ..];
}

fn stopsWithoutArgs(comptime template: []const u8) []const u8 {
    @setEvalBranchQuota(100_000);
    const at = std.mem.indexOf(u8, template, ",\"input_depset\":0}").?;
    return template[0..at] ++ ",\"input_depset\":0,\"stops_without_args\":true}" ++ template[at + ",\"input_depset\":0}".len ..];
}

fn replayTest(comptime rule: []const u8, comptime name: []const u8) []const u8 {
    return rule ++ " \"" ++ name ++ "\" {\n    srcs \"src.txt\"\n    outs \"" ++ name ++ ".out\"\n    cmd \"echo built > t/" ++ name ++ ".out\"\n" ++
        "    entrypoint \"/bin/sh\" \"-c\" \"echo ran >> \\\"$SINDRI_WORKSPACE_ROOT/" ++ name ++ ".ran\\\"\"\n    pass_through_env \"PATH\" \"HOME\"\n}\n";
}

const Replay = struct {
    io: Io,
    gpa: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    root: [:0]const u8,
    cfg: select_mod.BuildConfig,
    compiler: wat_fixture.TemplateCompiler = .{},
    warn: Io.Writer.Allocating,
    host_env: std.process.Environ.Map,

    fn init(r: *Replay) !void {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        r.* = .{
            .io = io,
            .gpa = gpa,
            .tmp = std.testing.tmpDir(.{ .iterate = true }),
            .root = undefined,
            .cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64"),
            .warn = .init(gpa),
            .host_env = std.process.Environ.Map.init(gpa),
        };
        r.root = try r.tmp.dir.realPathFileAlloc(io, ".", gpa);
        try r.host_env.put("PATH", "/usr/bin:/bin");
        try writeWorkspace(io, r.tmp.dir);
        try r.tmp.dir.writeFile(io, .{ .sub_path = "rules/test_replay.zig", .data = comptime wat_fixture.declared("\"DefaultInfo\", \"TestInfo\"", withTestInfo(withRunSpec(wat_fixture.genrule_template, stops_run_spec))) });
        try r.tmp.dir.writeFile(io, .{ .sub_path = "rules/test_uncached.zig", .data = comptime wat_fixture.declared("\"DefaultInfo\", \"TestInfo\"", withTestInfo(stopsWithoutArgs(wat_fixture.stack_run_template))) });
        try r.tmp.dir.writeFile(io, .{ .sub_path = "rules/test_replays_nothing.zig", .data = comptime wat_fixture.declared("\"DefaultInfo\", \"TestInfo\"", withTestInfo(withRunSpec(wat_fixture.genrule_template, "\"run_spec\":{\"entrypoint\":\x01\"entrypoint\":\x02,\"pass_through_env\":\x01\"pass_through_env\":\x02,\"input_depset\":0}"))) });
        try r.tmp.dir.writeFile(io, .{ .sub_path = "t/BUILD.kdl", .data = comptime replayTest("test_replay", "replay") ++ replayTest("test_replays_nothing", "always") ++
            run("test_uncached", "uncached", "", "echo ran >> \\\"$SINDRI_WORKSPACE_ROOT/uncached.ran\\\"") });
    }

    fn deinit(r: *Replay) void {
        r.host_env.deinit();
        r.warn.deinit();
        r.cfg.deinit();
        r.gpa.free(r.root);
        r.tmp.cleanup();
    }

    fn test_(r: *Replay, extra_args: []const []const u8, always_run: bool, replayed: bool, summary: []const u8) !void {
        var events_out: Io.Writer.Allocating = .init(r.gpa);
        defer events_out.deinit();
        var log: build_events.Log = .init(r.io, r.gpa, 0, &events_out.writer);
        defer log.deinit();
        var sum = try pipeline.runTests(r.io, r.gpa, .{
            .workspace_root = r.root,
            .target_labels = &.{ "//t:always", "//t:replay", "//t:uncached" },
            .config = &r.cfg,
            .host_env = &r.host_env,
            .extra_args = extra_args,
            .always_run = always_run,
            .rule_compiler = r.compiler.compiler(),
            .warn_writer = &r.warn.writer,
            .build_events = &log,
        });
        defer sum.deinit();
        try log.finish();
        try std.testing.expect(!sum.failed());
        var out: Io.Writer.Allocating = .init(r.gpa);
        defer out.deinit();
        try test_report.writeSummary(&out.writer, sum.results);
        try std.testing.expectEqualStrings(summary, out.written());
        const events = events_out.written();
        try std.testing.expectEqual(replayed, contains(events, "\"event\":\"run_step_skipped\",\"target\":\"//t:replay\",\"reason\":\"cached\""));
        try std.testing.expectEqual(replayed, !contains(events, "\"event\":\"run_step_started\",\"target\":\"//t:replay\""));
        try std.testing.expect(contains(events, "\"event\":\"run_step_started\",\"target\":\"//t:uncached\""));
    }

    fn runs(r: *Replay, name: []const u8) !usize {
        const path = try std.fmt.allocPrint(r.gpa, "{s}.ran", .{name});
        defer r.gpa.free(path);
        const bytes = r.tmp.dir.readFileAlloc(r.io, path, r.gpa, .limited(4096)) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        defer r.gpa.free(bytes);
        return std.mem.count(u8, bytes, "ran\n");
    }

    fn expectRuns(r: *Replay, replay: usize, always: usize, uncached: usize) !void {
        try std.testing.expectEqual(replay, try r.runs("replay"));
        try std.testing.expectEqual(always, try r.runs("always"));
        try std.testing.expectEqual(uncached, try r.runs("uncached"));
    }
};

test "a cached test whose run step stops without arguments is replayed, not run, unless given args or --always-run" {
    var r: Replay = undefined;
    try r.init();
    defer r.deinit();

    try r.test_(&.{}, false, false,
        \\//t:always    PASSED
        \\//t:replay    PASSED
        \\//t:uncached  PASSED
        \\3 tests: 3 passed
        \\
    );
    try r.expectRuns(1, 1, 1);

    try r.test_(&.{}, false, true,
        \\//t:always    PASSED (cached)
        \\//t:replay    PASSED (cached, run step skipped)
        \\//t:uncached  PASSED
        \\3 tests: 3 passed (2 cached)
        \\
    );
    try r.expectRuns(1, 2, 2);

    try r.test_(&.{"arg"}, false, false,
        \\//t:always    PASSED
        \\//t:replay    PASSED
        \\//t:uncached  PASSED
        \\3 tests: 3 passed
        \\
    );
    try r.expectRuns(2, 3, 3);

    try r.test_(&.{}, true, false,
        \\//t:always    PASSED (cached)
        \\//t:replay    PASSED (cached)
        \\//t:uncached  PASSED
        \\3 tests: 3 passed (2 cached)
        \\
    );
    try r.expectRuns(3, 4, 4);
}

test "a failed action is never replayed: its test fails and its run step does not run" {
    var r: Replay = undefined;
    try r.init();
    defer r.deinit();
    try r.tmp.dir.writeFile(r.io, .{ .sub_path = "t/BUILD.kdl", .data = "test_replay \"replay\" {\n    srcs \"src.txt\"\n    outs \"replay.out\"\n    cmd \"exit 6\"\n" ++
        "    entrypoint \"/bin/sh\" \"-c\" \"echo ran >> \\\"$SINDRI_WORKSPACE_ROOT/replay.ran\\\"\"\n    pass_through_env \"PATH\" \"HOME\"\n}\n" });
    for (0..2) |_| {
        var sum = try pipeline.runTests(r.io, r.gpa, .{
            .workspace_root = r.root,
            .target_labels = &.{"//t:replay"},
            .config = &r.cfg,
            .host_env = &r.host_env,
            .rule_compiler = r.compiler.compiler(),
            .warn_writer = &r.warn.writer,
        });
        defer sum.deinit();
        try std.testing.expect(sum.failed());
        try std.testing.expectEqual(test_report.Status.failed, sum.results[0].status);
        try std.testing.expect(!sum.results[0].cached);
    }
    try std.testing.expectEqual(@as(usize, 0), try r.runs("replay"));
}
