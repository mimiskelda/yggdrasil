const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const select_mod = @import("../loader/select.zig");
const pipeline = @import("pipeline.zig");
const build_events = @import("build_events.zig");
const wat_fixture = @import("../roc_host/wat_fixture.zig");

const test_info = ",{\"name\":\"TestInfo\",\"fields\":[]}]}";

fn withTestInfo(comptime template: []const u8) []const u8 {
    return template[0 .. template.len - 2] ++ test_info;
}

fn genrule(comptime name: []const u8, comptime extra: []const u8, comptime cmd: []const u8) []const u8 {
    return "genrule \"" ++ name ++ "\" {\n    srcs \"src.txt\"\n    outs \"" ++ name ++ ".out\"\n" ++ extra ++
        "    cmd \"" ++ cmd ++ "\"\n}\n";
}

fn run(comptime rule: []const u8, comptime name: []const u8, comptime extra: []const u8, comptime script: []const u8) []const u8 {
    return rule ++ " \"" ++ name ++ "\" {\n    srcs \"src.txt\"\n" ++ extra ++
        "    entrypoint \"/bin/sh\" \"-c\" \"" ++ script ++ "\"\n    pass_through_env \"PATH\" \"HOME\"\n}\n";
}

fn writeWorkspace(io: Io, dir: Io.Dir) !void {
    try dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"events\"\nrules_dir \"rules\"\n" });
    try wat_fixture.writeStubRules(io, dir, "rules");
    try dir.writeFile(io, .{ .sub_path = "rules/test_genrule.roc", .data = comptime wat_fixture.declared("\"DefaultInfo\", \"TestInfo\"", withTestInfo(wat_fixture.genrule_template)) });
    try dir.writeFile(io, .{ .sub_path = "rules/test_run.roc", .data = comptime wat_fixture.declared("\"DefaultInfo\", \"TestInfo\"", withTestInfo(wat_fixture.stack_run_template)) });
    inline for (.{ "lib", "t", "r" }) |pkg| {
        try dir.createDirPath(io, pkg);
        try dir.writeFile(io, .{ .sub_path = pkg ++ "/src.txt", .data = pkg });
    }
    try dir.writeFile(io, .{ .sub_path = "lib/BUILD.kdl", .data = comptime genrule("gen", "", "echo generated; echo gen > lib/gen.out") ++
        genrule("bad", "", "echo broken >&2; exit 4") ++
        genrule("after", "    deps \"//lib:bad\"\n", "cat lib/bad.out > lib/after.out") });
    try dir.writeFile(io, .{ .sub_path = "t/BUILD.kdl", .data = comptime "test_" ++ genrule("pass", "    deps \"//lib:gen\"\n", "cat lib/gen.out > t/pass.out") ++
        run("test_run", "smoke", "", "echo smoke-out; exit 3") ++
        run("test_run", "smoke_ok", "", "true") ++
        "test_" ++ genrule("skipped", "    deps \"//lib:bad\"\n", "true") ++
        "test_" ++ genrule("flaky_bad", "", "exit 6") ++
        run("test_run", "needs_bad", "    deps \"//lib:bad\"\n", "true") });
    try dir.writeFile(io, .{ .sub_path = "r/BUILD.kdl", .data = comptime run("stack_run", "ok", "", "true") ++
        run("stack_run", "fail", "", "exit 7") ++
        run("stack_run", "after", "    deps \"//r:fail\"\n", "true") });
}

fn zeroClock(io: Io) i96 {
    _ = io;
    return 0;
}

const Fixture = struct {
    gpa: Allocator,
    io: Io,
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    cfg: select_mod.BuildConfig,
    compiler: wat_fixture.TemplateCompiler = .{},
    warn: Io.Writer.Allocating,
    host_env: std.process.Environ.Map,

    fn init(self: *Fixture, gpa: Allocator, io: Io) !void {
        self.gpa = gpa;
        self.io = io;
        self.tmp = std.testing.tmpDir(.{ .iterate = true });
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        try writeWorkspace(io, self.tmp.dir);
        self.cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64");
        self.compiler = .{};
        self.warn = .init(gpa);
        self.host_env = std.process.Environ.Map.init(gpa);
        try self.host_env.put("PATH", "/usr/bin:/bin");
    }

    fn deinit(self: *Fixture) void {
        self.host_env.deinit();
        self.warn.deinit();
        self.cfg.deinit();
        self.gpa.free(self.root);
        self.tmp.cleanup();
    }

    const Invocation = enum { build, run, @"test" };

    fn stream(self: *Fixture, comptime command: Invocation, args: []const []const u8, labels: []const []const u8, keep_going: bool) ![]u8 {
        var out: Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        var log: build_events.Log = .init(self.gpa, self.io, 0, &out.writer);
        defer log.deinit();
        log.clock = zeroClock;
        log.start();
        log.invocationStarted(.{
            .command = @tagName(command),
            .args = args,
            .cwd = self.root,
            .workspace = self.root,
            .start_unix_ms = 0,
            .sindri = .{ .executable_sha256 = null },
        });
        var diag = pipeline.Diagnostic.init(self.gpa);
        defer diag.deinit();
        var failure: ?anyerror = null;
        var code: u8 = 0;
        switch (command) {
            .build => {
                if (pipeline.buildTarget(self.io, self.gpa, .{
                    .workspace_root = self.root,
                    .target_labels = labels,
                    .config = &self.cfg,
                    .rule_compiler = self.compiler.compiler(),
                    .max_jobs = 1,
                    .diagnostic = &diag,
                    .warn_writer = &self.warn.writer,
                    .keep_going = keep_going,
                    .build_events = &log,
                })) |summary| {
                    var s = summary;
                    s.deinit();
                } else |err| {
                    failure = err;
                    code = 1;
                }
            },
            .run => {
                var summary = try pipeline.runTarget(self.io, self.gpa, .{
                    .workspace_root = self.root,
                    .target_labels = labels,
                    .config = &self.cfg,
                    .host_env = &self.host_env,
                    .rule_compiler = self.compiler.compiler(),
                    .max_jobs = 1,
                    .diagnostic = &diag,
                    .warn_writer = &self.warn.writer,
                    .capture_output = true,
                    .keep_going = keep_going,
                    .build_events = &log,
                });
                defer summary.deinit();
                if (summary.exit_code != 0) code = 1;
            },
            .@"test" => {
                var summary = try pipeline.runTests(self.io, self.gpa, .{
                    .workspace_root = self.root,
                    .target_labels = labels,
                    .config = &self.cfg,
                    .host_env = &self.host_env,
                    .rule_compiler = self.compiler.compiler(),
                    .max_jobs = 1,
                    .diagnostic = &diag,
                    .warn_writer = &self.warn.writer,
                    .flaky_attempts = 2,
                    .build_events = &log,
                });
                defer summary.deinit();
                if (summary.failed()) code = 1;
            },
        }
        log.invocationFinished(code, failure);
        try log.finish();
        return normalize(self.gpa, out.written(), self.root);
    }
};

fn normalize(gpa: Allocator, stream: []const u8, root: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const key = "\"duration_ms\":";
    var i: usize = 0;
    while (i < stream.len) {
        if (std.mem.startsWith(u8, stream[i..], root)) {
            try out.appendSlice(gpa, "/workspace");
            i += root.len;
        } else if (std.mem.startsWith(u8, stream[i..], key)) {
            try out.appendSlice(gpa, key ++ "0");
            i += key.len;
            while (i < stream.len and std.ascii.isDigit(stream[i])) i += 1;
        } else {
            try out.append(gpa, stream[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(gpa);
}

fn expectGolden(comptime name: []const u8, actual: []const u8) !void {
    const golden = @embedFile("testdata/build_events/" ++ name);
    std.testing.expectEqualStrings(golden, actual) catch |err| {
        std.debug.print("\n--- actual {s} ---\n{s}--- end ---\n", .{ name, actual });
        return err;
    };
}

test "build event streams of a cache miss, a failing action, a cache hit, a failing test, retries and run steps match the golden streams" {
    const gpa = std.testing.allocator;
    var fx: Fixture = undefined;
    try fx.init(gpa, std.testing.io);
    defer fx.deinit();

    const miss = try fx.stream(.build, &.{ "build", "-k", "//lib/..." }, &.{ "//lib:after", "//lib:bad", "//lib:gen" }, true);
    defer gpa.free(miss);
    try expectGolden("build_miss.ndjson", miss);

    const hit = try fx.stream(.build, &.{ "build", "//lib:gen" }, &.{"//lib:gen"}, false);
    defer gpa.free(hit);
    try expectGolden("build_hit.ndjson", hit);

    const tests = try fx.stream(.@"test", &.{ "test", "//t/...", "--flaky-attempts=2" }, &.{ "//t:flaky_bad", "//t:needs_bad", "//t:pass", "//t:skipped", "//t:smoke", "//t:smoke_ok" }, true);
    defer gpa.free(tests);
    try expectGolden("test.ndjson", tests);
    const last_log = try fx.tmp.dir.readFileAlloc(fx.io, ".sindri/logs/t+smoke=run.attempt-2.log", gpa, .limited(1 << 16));
    defer gpa.free(last_log);
    try std.testing.expect(std.mem.indexOf(u8, last_log, "smoke-out") != null);

    const runs = try fx.stream(.run, &.{ "run", "-k", "//r/..." }, &.{ "//r:after", "//r:fail", "//r:ok" }, true);
    defer gpa.free(runs);
    try expectGolden("run.ndjson", runs);
}
