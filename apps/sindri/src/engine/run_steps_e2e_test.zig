const std = @import("std");
const Io = std.Io;
const select_mod = @import("../loader/select.zig");
const pipeline = @import("pipeline.zig");
const build_events = @import("build_events.zig");
const test_report = @import("test_report.zig");
const wat_fixture = @import("../rule_host/wat_fixture.zig");

fn withProvider(comptime template: []const u8, comptime name: []const u8) []const u8 {
    return template[0 .. template.len - 2] ++ ",{\"name\":\"" ++ name ++ "\",\"fields\":[]}]}";
}

fn withLock(comptime template: []const u8, comptime lock: []const u8) []const u8 {
    const marker = "\"input_depset\":0}";
    const at = std.mem.indexOf(u8, template, marker).?;
    return template[0..at] ++ "\"input_depset\":0,\"locks\":[\"" ++ lock ++ "\"]}" ++ template[at + marker.len ..];
}

const test_run = withProvider(wat_fixture.stack_run_template, "TestInfo");

const Target = struct { rule: []const u8, name: []const u8, attrs: []const u8 = "", script: []const u8 };

fn writeWorkspace(io: Io, dir: Io.Dir, comptime targets: []const Target) !void {
    try dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"steps\"\nrules_dir \"rules\"\n" });
    try wat_fixture.writeStubRules(io, dir, "rules");
    try dir.writeFile(io, .{ .sub_path = "rules/test_run.zig", .data = comptime wat_fixture.declared("\"DefaultInfo\", \"TestInfo\"", test_run) });
    try dir.writeFile(io, .{ .sub_path = "rules/locked_test.zig", .data = comptime wat_fixture.declared("\"DefaultInfo\", \"TestInfo\"", withLock(test_run, "shared")) });
    try dir.writeFile(io, .{ .sub_path = "rules/test_genrule.zig", .data = comptime wat_fixture.declared("\"DefaultInfo\", \"TestInfo\"", withProvider(wat_fixture.genrule_template, "TestInfo")) });
    try dir.writeFile(io, .{ .sub_path = "rules/check_run.zig", .data = comptime wat_fixture.declared("\"DefaultInfo\", \"CheckInfo\"", withProvider(wat_fixture.stack_run_template, "CheckInfo")) });
    try dir.writeFile(io, .{ .sub_path = "rules/fix_run.zig", .data = comptime wat_fixture.declared("\"DefaultInfo\", \"FixInfo\"", withProvider(wat_fixture.stack_run_template, "FixInfo")) });
    try dir.createDirPath(io, "s");
    try dir.writeFile(io, .{ .sub_path = "s/src.txt", .data = "src" });
    comptime var build: []const u8 = "";
    inline for (targets) |t| {
        if (comptime std.mem.eql(u8, t.rule, "test_genrule")) {
            build = build ++ t.rule ++ " \"" ++ t.name ++ "\" {\n    srcs \"src.txt\"\n    outs \"" ++ t.name ++ ".out\"\n" ++ t.attrs ++
                "    cmd \"" ++ t.script ++ "\"\n}\n";
        } else {
            try dir.writeFile(io, .{ .sub_path = "s/" ++ t.name ++ ".sh", .data = "W=\"$SINDRI_WORKSPACE_ROOT\"\n" ++ t.script ++ "\n" });
            build = build ++ t.rule ++ " \"" ++ t.name ++ "\" {\n    srcs \"" ++ t.name ++ ".sh\"\n" ++ t.attrs ++
                "    entrypoint \"/bin/sh\" \"s/" ++ t.name ++ ".sh\"\n    pass_through_env \"PATH\" \"HOME\"\n}\n";
        }
    }
    try dir.writeFile(io, .{ .sub_path = "s/BUILD.kdl", .data = build });
}

fn waitFor(comptime file: []const u8) []const u8 {
    return "i=0; while [ ! -e \"$W/" ++ file ++ "\" ]; do sleep 0.05; i=$((i+1)); [ $i -lt 200 ] || exit 9; done";
}

fn exclusive(comptime dir: []const u8) []const u8 {
    return "mkdir \"$W/" ++ dir ++ "\" || exit 8; sleep 0.3; rmdir \"$W/" ++ dir ++ "\"";
}

fn besideFix(comptime name: []const u8) []const u8 {
    const no_fix = "[ ! -e \"$W/fix.run\" ] || exit 6";
    return no_fix ++ "; touch \"$W/" ++ name ++ ".run\"; sleep 0.3; rm \"$W/" ++ name ++ ".run\"; " ++ no_fix;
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

    fn init(self: *Fixture, comptime targets: []const Target) !void {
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
        try writeWorkspace(io, self.tmp.dir, targets);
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

    fn options(self: *Fixture, labels: []const []const u8, jobs: usize) pipeline.RunOptions {
        return .{
            .workspace_root = self.root,
            .target_labels = labels,
            .config = &self.cfg,
            .host_env = &self.host_env,
            .rule_compiler = self.compiler.compiler(),
            .diagnostic = &self.diag,
            .warn_writer = &self.warn.writer,
            .run_output = &self.out.writer,
            .max_jobs = jobs,
            .keep_going = true,
            .build_events = self.events,
        };
    }

    fn tests(self: *Fixture, labels: []const []const u8, jobs: usize) ![]u8 {
        var sum = try pipeline.runTests(self.io, self.gpa, self.options(labels, jobs));
        defer sum.deinit();
        var out: Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        try test_report.writeSummary(&out.writer, sum.results);
        return out.toOwnedSlice();
    }
};

test "two independent test run steps run at the same time" {
    var fx: Fixture = undefined;
    try fx.init(&.{
        .{ .rule = "test_run", .name = "a", .script = "touch \"$W/a.ready\"; " ++ waitFor("b.ready") },
        .{ .rule = "test_run", .name = "b", .script = "touch \"$W/b.ready\"; " ++ waitFor("a.ready") },
    });
    defer fx.deinit();

    const summary = try fx.tests(&.{ "//s:a", "//s:b" }, 4);
    defer fx.gpa.free(summary);
    try std.testing.expectEqualStrings(
        \\//s:a  PASSED
        \\//s:b  PASSED
        \\2 tests: 2 passed
        \\
    , summary);
}

test "a test run step starts while an unrelated slow action still runs" {
    var fx: Fixture = undefined;
    try fx.init(&.{
        .{ .rule = "test_genrule", .name = "slow", .script = "sleep 2; touch s/slow.out" },
        .{ .rule = "test_run", .name = "quick", .script = "true" },
    });
    defer fx.deinit();
    var stream: Io.Writer.Allocating = .init(fx.gpa);
    defer stream.deinit();
    var log: build_events.Log = .init(fx.io, fx.gpa, 0, &stream.writer);
    defer log.deinit();
    log.start();
    fx.events = &log;

    const summary = try fx.tests(&.{ "//s:quick", "//s:slow" }, 4);
    defer fx.gpa.free(summary);
    try log.finish();
    try std.testing.expectEqualStrings(
        \\//s:quick  PASSED
        \\//s:slow   PASSED
        \\2 tests: 2 passed
        \\
    , summary);
    const events = stream.written();
    const quick_done = std.mem.indexOf(u8, events, "\"event\":\"run_step_finished\",\"target\":\"//s:quick\"").?;
    const slow_done = std.mem.indexOf(u8, events, "\"event\":\"action_finished\",\"action\":\"//s:slow#0\"").?;
    try std.testing.expect(quick_done < slow_done);
}

test "run steps that name the same lock never overlap, and other steps still run beside them" {
    var fx: Fixture = undefined;
    try fx.init(&.{
        .{ .rule = "locked_test", .name = "l1", .script = exclusive("lock") },
        .{ .rule = "locked_test", .name = "l2", .script = exclusive("lock") },
        .{ .rule = "locked_test", .name = "l3", .script = exclusive("lock") },
        .{ .rule = "test_run", .name = "free", .script = waitFor("lock") },
    });
    defer fx.deinit();

    const summary = try fx.tests(&.{ "//s:free", "//s:l1", "//s:l2", "//s:l3" }, 4);
    defer fx.gpa.free(summary);
    try std.testing.expectEqualStrings(
        \\//s:free  PASSED
        \\//s:l1    PASSED
        \\//s:l2    PASSED
        \\//s:l3    PASSED
        \\4 tests: 4 passed
        \\
    , summary);
}

test "with -j 1 every run step runs alone" {
    var fx: Fixture = undefined;
    try fx.init(&.{
        .{ .rule = "test_run", .name = "a", .script = exclusive("one") },
        .{ .rule = "test_run", .name = "b", .script = exclusive("one") },
        .{ .rule = "test_run", .name = "c", .script = exclusive("one") },
    });
    defer fx.deinit();

    const summary = try fx.tests(&.{ "//s:a", "//s:b", "//s:c" }, 1);
    defer fx.gpa.free(summary);
    try std.testing.expectEqualStrings(
        \\//s:a  PASSED
        \\//s:b  PASSED
        \\//s:c  PASSED
        \\3 tests: 3 passed
        \\
    , summary);
}

test "a fix run step runs while no other run step does" {
    var fx: Fixture = undefined;
    try fx.init(&.{
        .{ .rule = "check_run", .name = "c1", .script = besideFix("c1") },
        .{ .rule = "check_run", .name = "c2", .script = besideFix("c2") },
        .{ .rule = "check_run", .name = "c3", .script = besideFix("c3") },
        .{ .rule = "fix_run", .name = "fix", .script = "for f in \"$W\"/*.run; do [ ! -e \"$f\" ] || exit 7; done; touch \"$W/fix.run\"; sleep 0.3; rm \"$W/fix.run\"" },
    });
    defer fx.deinit();

    var sum = try pipeline.runTarget(fx.io, fx.gpa, fx.options(&.{ "//s:c1", "//s:c2", "//s:c3", "//s:fix" }, 4));
    defer sum.deinit();
    try std.testing.expectEqual(@as(i32, 0), sum.exit_code);
    try std.testing.expectEqual(@as(usize, 4), sum.results.len);
}

test "a failed run step among several, or one killed by a signal, is named in the diagnostic" {
    var fx: Fixture = undefined;
    try fx.init(&.{
        .{ .rule = "check_run", .name = "ok", .script = "exit 0" },
        .{ .rule = "check_run", .name = "bad", .script = "exit 3" },
        .{ .rule = "check_run", .name = "sig", .script = "kill -TERM $$" },
    });
    defer fx.deinit();

    var several = fx.options(&.{ "//s:ok", "//s:bad" }, 2);
    several.keep_going = false;
    var sum = try pipeline.runTarget(fx.io, fx.gpa, several);
    defer sum.deinit();
    try std.testing.expectEqual(@as(i32, 3), sum.exit_code);
    try std.testing.expectEqualStrings("run target //s:bad exited with code 3", fx.diag.get().?);

    fx.diag.clear();
    var alone = fx.options(&.{"//s:bad"}, 1);
    alone.keep_going = false;
    var bad = try pipeline.runTarget(fx.io, fx.gpa, alone);
    defer bad.deinit();
    try std.testing.expectEqual(@as(i32, 3), bad.exit_code);
    try std.testing.expectEqual(null, fx.diag.get());

    var killed = fx.options(&.{"//s:sig"}, 1);
    killed.keep_going = false;
    var sig = try pipeline.runTarget(fx.io, fx.gpa, killed);
    defer sig.deinit();
    try std.testing.expectEqual(@as(i32, -15), sig.exit_code);
    try std.testing.expectEqualStrings("run target //s:sig was killed by signal 15", fx.diag.get().?);
}
