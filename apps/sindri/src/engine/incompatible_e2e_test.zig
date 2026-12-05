const std = @import("std");
const Io = std.Io;
const select_mod = @import("../loader/select.zig");
const pipeline = @import("pipeline.zig");
const test_report = @import("test_report.zig");
const toolchains = @import("toolchains.zig");
const wat_fixture = @import("../roc_host/wat_fixture.zig");

const host = toolchains.Platform.host;

const foreign: toolchains.Platform = if (std.mem.eql(u8, host.os, "linux") and std.mem.eql(u8, host.arch, "x86_64"))
    .{ .os = "linux", .arch = "aarch64" }
else
    .{ .os = "linux", .arch = "x86_64" };

const runs_on_target = "    runs_on \"target\"\n";

const test_info = ",{\"name\":\"TestInfo\",\"fields\":[]}]}";

fn writeWorkspace(io: Io, dir: Io.Dir) !void {
    try dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"incompatible\"\nrules_dir \"rules\"\n" });
    try wat_fixture.writeStubRules(io, dir, "rules");
    try dir.writeFile(io, .{ .sub_path = "rules/test_genrule.roc", .data = comptime wat_fixture.declared("\"DefaultInfo\", \"TestInfo\"", withTestInfo(wat_fixture.genrule_template)) });
    try dir.writeFile(io, .{ .sub_path = "rules/test_run.roc", .data = comptime wat_fixture.declared("\"DefaultInfo\", \"TestInfo\"", withTestInfo(wat_fixture.stack_run_template)) });
    inline for (.{ "n", "m", "c", "ok", "bad", "r", "t" }) |pkg| {
        try dir.createDirPath(io, pkg);
        try dir.writeFile(io, .{ .sub_path = pkg ++ "/src.txt", .data = pkg });
    }
    try dir.writeFile(io, .{ .sub_path = "n/BUILD.kdl", .data = comptime genrule("genrule", "native", runs_on_target, "echo native > n/native.out") });
    try dir.writeFile(io, .{ .sub_path = "m/BUILD.kdl", .data = comptime genrule("genrule", "other", runs_on_target, "echo other > m/other.out") });
    try dir.writeFile(io, .{ .sub_path = "c/BUILD.kdl", .data = comptime genrule("genrule", "top", "    deps \"//n:native\"\n", "cat n/native.out > c/top.out") });
    try dir.writeFile(io, .{ .sub_path = "ok/BUILD.kdl", .data = comptime genrule("genrule", "gen", "", "echo ok > ok/gen.out") });
    try dir.writeFile(io, .{ .sub_path = "bad/BUILD.kdl", .data = comptime genrule("genrule", "gen", "", "echo broken >&2; exit 3") });
    try dir.writeFile(io, .{ .sub_path = "t/BUILD.kdl", .data = comptime genrule("test_genrule", "native", runs_on_target, "touch t/native.out") ++
        genrule("test_genrule", "on_native", "    deps \"//n:native\"\n", "touch t/on_native.out") ++
        genrule("test_genrule", "pass", "", "touch t/pass.out") ++
        logRun("test_run", "t", "native_run", runs_on_target) ++
        logRun("test_run", "t", "run_pass", "") });
    inline for (.{ "native_run", "run_pass" }) |name| try writeLogScript(io, dir, "t", name, "test.log");
    const runs = .{
        .{ "on_native", "    deps \"//c:top\"\n" },
        .{ "fine", "" },
        .{ "native_run", runs_on_target },
        .{ "after_native", "    deps \"//r:native_run\"\n" },
    };
    comptime var build: []const u8 = "";
    inline for (runs) |r| {
        try writeLogScript(io, dir, "r", r[0], "run.log");
        build = build ++ comptime logRun("stack_run", "r", r[0], r[1]);
    }
    try dir.writeFile(io, .{ .sub_path = "r/BUILD.kdl", .data = build });
}

fn writeLogScript(io: Io, dir: Io.Dir, comptime pkg: []const u8, comptime name: []const u8, comptime log: []const u8) !void {
    try dir.writeFile(io, .{
        .sub_path = pkg ++ "/" ++ name ++ ".sh",
        .data = "echo " ++ name ++ " >> \"$SINDRI_WORKSPACE_ROOT/" ++ log ++ "\"\n",
    });
}

fn logRun(comptime rule: []const u8, comptime pkg: []const u8, comptime name: []const u8, comptime extra: []const u8) []const u8 {
    return rule ++ " \"" ++ name ++ "\" {\n    srcs \"" ++ name ++ ".sh\"\n" ++ extra ++
        "    entrypoint \"/bin/sh\" \"" ++ pkg ++ "/" ++ name ++ ".sh\"\n    pass_through_env \"PATH\" \"HOME\"\n}\n";
}

fn withTestInfo(comptime template: []const u8) []const u8 {
    return template[0 .. template.len - 2] ++ test_info;
}

fn withServeInfo(comptime template: []const u8) []const u8 {
    return template[0 .. template.len - 2] ++ ",{\"name\":\"ServeInfo\",\"fields\":[]}]}";
}

fn genrule(comptime rule: []const u8, comptime name: []const u8, comptime extra: []const u8, comptime cmd: []const u8) []const u8 {
    return rule ++ " \"" ++ name ++ "\" {\n    srcs \"src.txt\"\n    outs \"" ++ name ++ ".out\"\n" ++ extra ++
        "    cmd \"" ++ cmd ++ "\"\n}\n";
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: [:0]const u8,
    cfg: select_mod.BuildConfig,
    compiler: wat_fixture.TemplateCompiler = .{},
    warn: Io.Writer.Allocating,
    diag: pipeline.Diagnostic,

    fn init(self: *Fixture, target: toolchains.Platform) !void {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        self.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer self.tmp.cleanup();
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(self.root);
        try writeWorkspace(io, self.tmp.dir);
        self.cfg = select_mod.BuildConfig.init(gpa, target.os, target.arch);
        self.compiler = .{};
        self.warn = .init(gpa);
        self.diag = pipeline.Diagnostic.init(gpa);
    }

    fn deinit(self: *Fixture) void {
        self.diag.deinit();
        self.warn.deinit();
        self.cfg.deinit();
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn buildOptions(self: *Fixture, roots: []const []const u8) pipeline.BuildOptions {
        return .{
            .workspace_root = self.root,
            .target_labels = roots,
            .config = &self.cfg,
            .rule_compiler = self.compiler.compiler(),
            .max_jobs = 2,
            .diagnostic = &self.diag,
            .warn_writer = &self.warn.writer,
        };
    }

    fn exists(self: *Fixture, path: []const u8) bool {
        self.tmp.dir.access(std.testing.io, path, .{}) catch return false;
        return true;
    }
};

test "an incompatible action fails the build before anything runs, listing every such target" {
    const gpa = std.testing.allocator;
    var fx: Fixture = undefined;
    try fx.init(foreign);
    defer fx.deinit();

    try std.testing.expectError(
        error.IncompatibleActions,
        pipeline.buildTarget(std.testing.io, gpa, fx.buildOptions(&.{ "//c:top", "//m:other", "//ok:gen" })),
    );
    const want = try std.fmt.allocPrint(gpa,
        \\2 targets that must run on the target platform {0s}-{1s}, but this build executes on {2s}-{3s} (offered: {2s}-{3s}):
        \\  //m:other (needs {0s}-{1s})
        \\  //n:native (needs {0s}-{1s})
        \\Nothing was run.
    , .{ foreign.os, foreign.arch, host.os, host.arch });
    defer gpa.free(want);
    const msg = fx.diag.get().?;
    try std.testing.expect(std.mem.startsWith(u8, msg, want));
    try std.testing.expect(!contains(msg, "//c:top"));
    try std.testing.expect(!contains(msg, "//ok:gen"));
    try std.testing.expect(!fx.exists("sindri-out/ok/gen.out"));
    try std.testing.expect(!fx.exists(".sindri/logs"));
}

test "--skip-incompatible skips incompatible roots and dependents and builds the rest" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: Fixture = undefined;
    try fx.init(foreign);
    defer fx.deinit();

    var opts = fx.buildOptions(&.{ "//c:top", "//m:other", "//ok:gen", "//r:on_native" });
    opts.skip_incompatible = true;
    var sum = pipeline.buildTarget(io, gpa, opts) catch |err| {
        std.debug.print("{s}\n", .{fx.diag.get() orelse ""});
        return err;
    };
    defer sum.deinit();
    try std.testing.expectEqual(@as(usize, 3), sum.stats.incompatible);
    try std.testing.expectEqual(@as(usize, 1), sum.stats.executed + sum.stats.cache_hits);
    try std.testing.expectEqual(@as(usize, 3), sum.incompatible_roots.len);
    try std.testing.expectEqualStrings("//c:top", sum.incompatible_roots[0]);
    try std.testing.expectEqualStrings("//m:other", sum.incompatible_roots[1]);
    try std.testing.expectEqualStrings("//r:on_native", sum.incompatible_roots[2]);

    const ok = try fx.tmp.dir.readFileAlloc(io, "sindri-out/ok/gen.out", gpa, .limited(64));
    defer gpa.free(ok);
    try std.testing.expectEqualStrings("ok\n", ok);
    try std.testing.expect(!fx.exists("sindri-out/c/top.out"));
    try std.testing.expect(!fx.exists("sindri-out/m/other.out"));

    const warned = fx.warn.written();
    try std.testing.expect(contains(warned, "warning: --skip-incompatible: skipping 2 targets that must run on the target platform"));
    try std.testing.expect(contains(warned, "//m:other, //n:native, and what depends on them\n"));
    try std.testing.expect(fx.diag.get() == null);
}

test "--skip-incompatible with --keep-going reports a failure and the incompatible builds together" {
    const gpa = std.testing.allocator;
    var fx: Fixture = undefined;
    try fx.init(foreign);
    defer fx.deinit();

    var opts = fx.buildOptions(&.{ "//bad:gen", "//c:top", "//ok:gen" });
    opts.skip_incompatible = true;
    opts.keep_going = true;
    try std.testing.expectError(error.BuildFailed, pipeline.buildTarget(std.testing.io, gpa, opts));
    const msg = fx.diag.get().?;
    try std.testing.expect(std.mem.startsWith(u8, msg, "action //bad:gen#0 failed (exit code 3)\n"));
    try std.testing.expect(std.mem.endsWith(u8, msg,
        \\error: --keep-going: 1 action failed, 2 incompatible
        \\  build failed:  //bad:gen
        \\  build incompatible: //c:top (it or a dependency must run on the target platform)
        \\  build incompatible: //n:native (it or a dependency must run on the target platform)
    ));
    try std.testing.expect(fx.exists("sindri-out/ok/gen.out"));
}

test "run --skip-incompatible does not run a target whose build is incompatible and runs the rest" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: Fixture = undefined;
    try fx.init(foreign);
    defer fx.deinit();
    var host_env = std.process.Environ.Map.init(gpa);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin");

    var sum = pipeline.runTarget(io, gpa, .{
        .workspace_root = fx.root,
        .target_labels = &.{ "//r:fine", "//r:on_native" },
        .config = &fx.cfg,
        .host_env = &host_env,
        .rule_compiler = fx.compiler.compiler(),
        .diagnostic = &fx.diag,
        .warn_writer = &fx.warn.writer,
        .capture_output = true,
        .skip_incompatible = true,
    }) catch |err| {
        std.debug.print("{s}\n", .{fx.diag.get() orelse ""});
        return err;
    };
    defer sum.deinit();
    try std.testing.expectEqual(@as(i32, 0), sum.exit_code);
    try std.testing.expectEqual(@as(usize, 1), sum.results.len);
    try std.testing.expectEqualStrings("//r:fine", sum.results[0].label);
    const log = try fx.tmp.dir.readFileAlloc(io, "run.log", gpa, .limited(4096));
    defer gpa.free(log);
    try std.testing.expectEqualStrings("fine\n", log);
}

test "test reports a test needing the target platform as incompatible, not failed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: Fixture = undefined;
    try fx.init(foreign);
    defer fx.deinit();
    var host_env = std.process.Environ.Map.init(gpa);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin");

    var opts: pipeline.RunOptions = .{
        .workspace_root = fx.root,
        .target_labels = &.{ "//t:native", "//t:on_native", "//t:pass" },
        .config = &fx.cfg,
        .host_env = &host_env,
        .rule_compiler = fx.compiler.compiler(),
        .diagnostic = &fx.diag,
        .warn_writer = &fx.warn.writer,
    };
    try std.testing.expectError(error.IncompatibleActions, pipeline.runTests(io, gpa, opts));
    try std.testing.expect(contains(fx.diag.get().?, "  //t:native (needs "));

    opts.skip_incompatible = true;
    var sum = try pipeline.runTests(io, gpa, opts);
    defer sum.deinit();
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try test_report.writeSummary(&out.writer, sum.results);
    try std.testing.expectEqualStrings(
        \\//t:native     INCOMPATIBLE (needs the target platform)
        \\//t:on_native  INCOMPATIBLE (needs the target platform)
        \\//t:pass       PASSED
        \\3 tests: 1 passed, 2 incompatible
        \\
    , out.written());
    try std.testing.expectEqual(@as(usize, 0), sum.dependency_failures.len);
    try std.testing.expect(!sum.failed());
}

test "an action that must run on the target platform runs when the build executes there" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: Fixture = undefined;
    try fx.init(host);
    defer fx.deinit();

    var sum = pipeline.buildTarget(io, gpa, fx.buildOptions(&.{ "//c:top", "//m:other" })) catch |err| {
        std.debug.print("{s}\n", .{fx.diag.get() orelse ""});
        return err;
    };
    defer sum.deinit();
    try std.testing.expectEqual(@as(usize, 0), sum.stats.incompatible);
    try std.testing.expectEqual(@as(usize, 0), sum.incompatible_roots.len);
    try std.testing.expect(!contains(fx.warn.written(), "--skip-incompatible"));
    const top = try fx.tmp.dir.readFileAlloc(io, "sindri-out/c/top.out", gpa, .limited(64));
    defer gpa.free(top);
    try std.testing.expectEqualStrings("native\n", top);
    try std.testing.expect(fx.exists("sindri-out/m/other.out"));
}

fn runOptions(fx: *Fixture, host_env: *const std.process.Environ.Map, roots: []const []const u8) pipeline.RunOptions {
    return .{
        .workspace_root = fx.root,
        .target_labels = roots,
        .config = &fx.cfg,
        .host_env = host_env,
        .rule_compiler = fx.compiler.compiler(),
        .diagnostic = &fx.diag,
        .warn_writer = &fx.warn.writer,
        .capture_output = true,
    };
}

test "a run step that must run on the target platform fails run before anything runs when the target is not the host" {
    const gpa = std.testing.allocator;
    var fx: Fixture = undefined;
    try fx.init(foreign);
    defer fx.deinit();
    var host_env = std.process.Environ.Map.init(gpa);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin");

    try std.testing.expectError(error.IncompatibleActions, pipeline.runTarget(std.testing.io, gpa, runOptions(&fx, &host_env, &.{ "//ok:gen", "//r:after_native", "//r:fine" })));
    const want = try std.fmt.allocPrint(gpa,
        \\1 target whose run step must run on the target platform {0s}-{1s}, but run steps run on the host, {2s}-{3s}:
        \\  //r:native_run (its run step needs {0s}-{1s})
        \\Nothing was run. Run steps always run on the host
    , .{ foreign.os, foreign.arch, host.os, host.arch });
    defer gpa.free(want);
    const msg = fx.diag.get().?;
    try std.testing.expect(std.mem.startsWith(u8, msg, want));
    try std.testing.expect(!contains(msg, "//r:after_native"));
    try std.testing.expect(!fx.exists("run.log"));
    try std.testing.expect(!fx.exists("sindri-out/ok/gen.out"));
}

test "run --skip-incompatible skips a run step that must run on the target platform and what depends on it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: Fixture = undefined;
    try fx.init(foreign);
    defer fx.deinit();
    var host_env = std.process.Environ.Map.init(gpa);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin");

    var opts = runOptions(&fx, &host_env, &.{ "//r:after_native", "//r:fine", "//r:native_run" });
    opts.skip_incompatible = true;
    var sum = pipeline.runTarget(io, gpa, opts) catch |err| {
        std.debug.print("{s}\n", .{fx.diag.get() orelse ""});
        return err;
    };
    defer sum.deinit();
    try std.testing.expectEqual(@as(i32, 0), sum.exit_code);
    try std.testing.expectEqual(@as(usize, 1), sum.results.len);
    const log = try fx.tmp.dir.readFileAlloc(io, "run.log", gpa, .limited(4096));
    defer gpa.free(log);
    try std.testing.expectEqualStrings("fine\n", log);
    try std.testing.expect(contains(fx.warn.written(), "warning: --skip-incompatible: skipping 1 target whose run step must run on the target platform"));
    try std.testing.expect(contains(fx.warn.written(), ": //r:native_run, and what depends on them\n"));
}

test "a serve check ignores a run step --skip-incompatible skips" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: Fixture = undefined;
    try fx.init(foreign);
    defer fx.deinit();
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "rules/serve_run.roc", .data = comptime wat_fixture.declared("\"DefaultInfo\", \"ServeInfo\"", withServeInfo(wat_fixture.stack_run_template)) });
    try fx.tmp.dir.createDirPath(io, "s");
    inline for (.{ "dev", "blocked" }) |name| try writeLogScript(io, fx.tmp.dir, "s", name, "run.log");
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "s/BUILD.kdl", .data = comptime logRun("serve_run", "s", "dev", "") ++
        logRun("serve_run", "s", "blocked", "    deps \"//r:native_run\"\n") });
    var host_env = std.process.Environ.Map.init(gpa);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin");

    var opts = runOptions(&fx, &host_env, &.{ "//r:native_run", "//s:blocked", "//s:dev" });
    opts.skip_incompatible = true;
    var sum = pipeline.runTarget(io, gpa, opts) catch |err| {
        std.debug.print("{s}\n", .{fx.diag.get() orelse ""});
        return err;
    };
    defer sum.deinit();
    try std.testing.expectEqual(@as(usize, 1), sum.results.len);
    try std.testing.expectEqualStrings("//s:dev", sum.results[0].label);
    const log = try fx.tmp.dir.readFileAlloc(io, "run.log", gpa, .limited(4096));
    defer gpa.free(log);
    try std.testing.expectEqualStrings("dev\n", log);
}

test "test reports a run step needing the target platform as incompatible, or fails without the flag" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fx: Fixture = undefined;
    try fx.init(foreign);
    defer fx.deinit();
    var host_env = std.process.Environ.Map.init(gpa);
    defer host_env.deinit();
    try host_env.put("PATH", "/usr/bin:/bin");

    var opts = runOptions(&fx, &host_env, &.{ "//t:native_run", "//t:run_pass" });
    try std.testing.expectError(error.IncompatibleActions, pipeline.runTests(io, gpa, opts));
    try std.testing.expect(contains(fx.diag.get().?, "  //t:native_run (its run step needs "));
    try std.testing.expect(!fx.exists("test.log"));

    opts.skip_incompatible = true;
    var sum = try pipeline.runTests(io, gpa, opts);
    defer sum.deinit();
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try test_report.writeSummary(&out.writer, sum.results);
    try std.testing.expectEqualStrings(
        \\//t:native_run  INCOMPATIBLE (needs the target platform)
        \\//t:run_pass    PASSED
        \\2 tests: 1 passed, 1 incompatible
        \\
    , out.written());
    try std.testing.expect(!sum.failed());
    const log = try fx.tmp.dir.readFileAlloc(io, "test.log", gpa, .limited(4096));
    defer gpa.free(log);
    try std.testing.expectEqualStrings("run_pass\n", log);
}

test "a run step that must run on the target platform runs when the target platform is the host, and build ignores run steps" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    {
        var fx: Fixture = undefined;
        try fx.init(host);
        defer fx.deinit();
        var host_env = std.process.Environ.Map.init(gpa);
        defer host_env.deinit();
        try host_env.put("PATH", "/usr/bin:/bin");
        var sum = pipeline.runTarget(io, gpa, runOptions(&fx, &host_env, &.{"//r:after_native"})) catch |err| {
            std.debug.print("{s}\n", .{fx.diag.get() orelse ""});
            return err;
        };
        defer sum.deinit();
        try std.testing.expectEqual(@as(i32, 0), sum.exit_code);
        const log = try fx.tmp.dir.readFileAlloc(io, "run.log", gpa, .limited(4096));
        defer gpa.free(log);
        try std.testing.expectEqualStrings("native_run\nafter_native\n", log);
        try std.testing.expectEqualStrings("", fx.warn.written());
    }
    {
        var fx: Fixture = undefined;
        try fx.init(foreign);
        defer fx.deinit();
        var sum = pipeline.buildTarget(io, gpa, fx.buildOptions(&.{"//r:native_run"})) catch |err| {
            std.debug.print("{s}\n", .{fx.diag.get() orelse ""});
            return err;
        };
        defer sum.deinit();
        try std.testing.expectEqual(@as(usize, 0), sum.incompatible_roots.len);
    }
}
