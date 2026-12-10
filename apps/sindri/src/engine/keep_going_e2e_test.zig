const std = @import("std");
const Io = std.Io;
const select_mod = @import("../loader/select.zig");
const pipeline = @import("pipeline.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");
const failure_report = @import("failure_report.zig");
const wat_fixture = @import("../rule_host/wat_fixture.zig");

fn writeWorkspace(io: Io, dir: Io.Dir) !void {
    try dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"keep-going\"\nrules_dir \"rules\"\n" });
    try wat_fixture.writeStubRules(io, dir, "rules");
    const genrules = .{
        .{ "a", "bad", "", "echo broken-a >&2; exit 3" },
        .{ "b", "bad", "", "echo broken-b >&2; exit 4" },
        .{ "c", "top", "    deps \"//a:bad\"\n", "cat a/bad.out > c/top.out" },
        .{ "ok", "gen", "", "echo ok > ok/gen.out" },
    };
    inline for (genrules) |g| {
        try dir.createDirPath(io, g[0]);
        try dir.writeFile(io, .{ .sub_path = g[0] ++ "/src.txt", .data = g[0] });
        try dir.writeFile(io, .{
            .sub_path = g[0] ++ "/BUILD.kdl",
            .data = "genrule \"" ++ g[1] ++ "\" {\n    srcs \"src.txt\"\n    outs \"" ++ g[1] ++ ".out\"\n" ++ g[2] ++
                "    cmd \"" ++ g[3] ++ "\"\n}\n",
        });
    }
    try dir.createDirPath(io, "r");
    const runs = .{
        .{ "fail", "", "exit 7" },
        .{ "after_fail", "    deps \"//r:fail\"\n", "" },
        .{ "needs_a", "    deps \"//c:top\"\n", "" },
        .{ "on_ok", "    deps \"//ok:gen\"\n", "" },
        .{ "fine", "", "" },
    };
    comptime var build: []const u8 = "";
    inline for (runs) |r| {
        try dir.writeFile(io, .{
            .sub_path = "r/" ++ r[0] ++ ".sh",
            .data = "echo " ++ r[0] ++ " >> \"$SINDRI_WORKSPACE_ROOT/run.log\"\n" ++ r[2] ++ "\n",
        });
        build = build ++ "stack_run \"" ++ r[0] ++ "\" {\n    srcs \"" ++ r[0] ++ ".sh\"\n" ++ r[1] ++
            "    entrypoint \"/bin/sh\" \"r/" ++ r[0] ++ ".sh\"\n    pass_through_env \"PATH\" \"HOME\"\n}\n";
    }
    try dir.writeFile(io, .{ .sub_path = "r/BUILD.kdl", .data = build });
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, haystack, needle) != null;
}

test "build --keep-going reports both failures, skips the dependent and builds the rest" {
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
    const roots: []const []const u8 = &.{ "//a:bad", "//b:bad", "//c:top", "//ok:gen" };

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.BuildFailed, pipeline.buildTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = roots,
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .max_jobs = 2,
        .diagnostic = &diag,
        .warn_writer = &warn.writer,
        .keep_going = true,
    }));
    const msg = diag.get().?;
    try std.testing.expect(std.mem.startsWith(u8, msg, "action //a:bad#0 failed (exit code 3)\n"));
    try std.testing.expect(contains(msg, "broken-a"));
    try std.testing.expect(contains(msg, "\n\nerror: action //b:bad#0 failed (exit code 4)\n"));
    try std.testing.expect(contains(msg, "broken-b"));
    try std.testing.expect(contains(msg,
        \\
        \\error: --keep-going: 2 actions failed, 1 skipped
        \\  build failed:  //a:bad
        \\  build failed:  //b:bad
        \\  build skipped: //c:top (a dependency failed)
    ));
    try std.testing.expect(std.mem.endsWith(u8, msg, "(a dependency failed)"));
    try tmp.dir.access(io, ".sindri/logs/a+bad=0.log", .{});
    try tmp.dir.access(io, ".sindri/logs/b+bad=0.log", .{});

    const ok = try tmp.dir.readFileAlloc(io, "sindri-out/ok/gen.out", gpa, .limited(64));
    defer gpa.free(ok);
    try std.testing.expectEqualStrings("ok\n", ok);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "sindri-out/c/top.out", .{}));

    var diag2 = pipeline.Diagnostic.init(gpa);
    defer diag2.deinit();
    try std.testing.expectError(error.ActionFailed, pipeline.buildTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = roots,
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .max_jobs = 1,
        .diagnostic = &diag2,
        .warn_writer = &warn.writer,
    }));
    try std.testing.expect(!contains(diag2.get().?, "--keep-going"));
    try std.testing.expect(!contains(diag2.get().?, "\n\nerror: "));
}

test "run --keep-going runs every target whose build and runnable deps succeeded" {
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

    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    var sum = try pipeline.runTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{ "//r:after_fail", "//r:fine", "//r:needs_a", "//r:on_ok" },
        .config = &cfg,
        .host_env = &host_env,
        .rule_compiler = compiler.compiler(),
        .diagnostic = &diag,
        .warn_writer = &warn.writer,
        .capture_output = true,
        .keep_going = true,
    });
    defer sum.deinit();
    try std.testing.expectEqual(@as(i32, 7), sum.exit_code);
    try std.testing.expectEqual(@as(usize, 3), sum.results.len);
    try std.testing.expectEqualStrings("//r:fail", sum.results[0].label);
    try std.testing.expectEqual(@as(i32, 7), sum.results[0].exit_code);
    try std.testing.expectEqualStrings("//r:fine", sum.results[1].label);
    try std.testing.expectEqualStrings("//r:on_ok", sum.results[2].label);

    const log = try tmp.dir.readFileAlloc(io, "run.log", gpa, .limited(4096));
    defer gpa.free(log);
    try std.testing.expectEqualStrings("fail\nfine\non_ok\n", log);

    const msg = diag.get().?;
    try std.testing.expect(std.mem.startsWith(u8, msg, "action //a:bad#0 failed (exit code 3)\n"));
    try std.testing.expect(!contains(msg, "//b:bad"));
    try std.testing.expect(contains(msg,
        \\
        \\error: --keep-going: 1 action failed, 1 skipped; 1 run target failed, 2 skipped
        \\  build failed:  //a:bad
        \\  build skipped: //c:top (a dependency failed)
        \\  run failed:    //r:fail (exit code 7)
        \\  run skipped:   //r:after_fail (its build or a runnable dependency failed)
        \\  run skipped:   //r:needs_a (its build or a runnable dependency failed)
    ));
}

fn writeForwardingWorkspace(io: Io, dir: Io.Dir, producer_cmd: []const u8) !void {
    try dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"forwarding\"\nrules_dir \"rules\"\n" });
    try wat_fixture.writeStubRules(io, dir, "rules");
    const forward_template =
        "{\"depsets\":[{\"direct\":[],\"generated\":[],\"transitive\":[\x03]}],\"actions\":[],\"run_spec\":null," ++
        "\"providers\":[{\"name\":\"DefaultInfo\",\"fields\":[{\"key\":\"files\",\"value\":{\"type\":\"depset\",\"value\":0}}]}]}";
    try dir.writeFile(io, .{ .sub_path = "rules/forward.zig", .data = comptime wat_fixture.declared("\"DefaultInfo\"", forward_template) });
    for ([_][]const u8{ "p", "f", "c" }) |pkg| try dir.createDirPath(io, pkg);
    try dir.writeFile(io, .{ .sub_path = "p/src.txt", .data = "p" });
    var buf: [512]u8 = undefined;
    try dir.writeFile(io, .{
        .sub_path = "p/BUILD.kdl",
        .data = try std.fmt.bufPrint(&buf, "genrule \"gen\" {{\n    srcs \"src.txt\"\n    outs \"gen.out\"\n    cmd \"{s}\"\n}}\n", .{producer_cmd}),
    });
    try dir.writeFile(io, .{
        .sub_path = "f/BUILD.kdl",
        .data = "forward \"fwd\" {\n    deps \"//p:gen\"\n}\nforward \"fwd2\" {\n    deps \"//f:fwd\"\n}\n" ++
            "forward \"diamond\" {\n    deps \"//f:fwd\" \"//p:gen\"\n}\n",
    });
    try dir.writeFile(io, .{ .sub_path = "c/src.txt", .data = "c" });
    try dir.writeFile(io, .{
        .sub_path = "c/BUILD.kdl",
        .data = "genrule \"use\" {\n    srcs \"src.txt\"\n    outs \"use.out\"\n    deps \"//f:fwd2\"\n    cmd \"cat p/gen.out > c/use.out\"\n}\n" ++
            "genrule \"use2\" {\n    srcs \"src.txt\"\n    outs \"use2.out\"\n    deps \"//f:diamond\"\n    cmd \"cat p/gen.out > c/use2.out\"\n}\n",
    });
}

test "an action waits for the producers its deps forward through targets without actions" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try writeForwardingWorkspace(io, tmp.dir, "sleep 1; echo produced > p/gen.out");

    var cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var warn: Io.Writer.Allocating = .init(gpa);
    defer warn.deinit();
    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    var sum = pipeline.buildTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{ "//c:use", "//c:use2" },
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .max_jobs = 4,
        .diagnostic = &diag,
        .warn_writer = &warn.writer,
    }) catch |err| {
        std.debug.print("{s}\n", .{diag.get() orelse ""});
        return err;
    };
    defer sum.deinit();
    try std.testing.expectEqual(@as(usize, 3), sum.stats.executed);
    for ([_][]const u8{ "sindri-out/c/use.out", "sindri-out/c/use2.out" }) |path| {
        const out = try tmp.dir.readFileAlloc(io, path, gpa, .limited(64));
        defer gpa.free(out);
        try std.testing.expectEqualStrings("produced\n", out);
    }
}

test "build --keep-going skips an action whose producer, forwarded without actions, failed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try writeForwardingWorkspace(io, tmp.dir, "echo broken-p >&2; exit 3");

    var cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var warn: Io.Writer.Allocating = .init(gpa);
    defer warn.deinit();
    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.BuildFailed, pipeline.buildTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{ "//c:use", "//c:use2" },
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .max_jobs = 4,
        .diagnostic = &diag,
        .warn_writer = &warn.writer,
        .keep_going = true,
    }));
    const msg = diag.get().?;
    try std.testing.expect(std.mem.startsWith(u8, msg, "action //p:gen#0 failed (exit code 3)\n"));
    try std.testing.expect(std.mem.endsWith(u8, msg,
        \\
        \\error: --keep-going: 1 action failed, 2 skipped
        \\  build failed:  //p:gen
        \\  build skipped: //c:use (a dependency failed)
        \\  build skipped: //c:use2 (a dependency failed)
    ));
}

test "build --keep-going --ci prints each failure's own output for labels that differ only in separators" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"collide\"\nrules_dir \"rules\"\n" });
    try wat_fixture.writeStubRules(io, tmp.dir, "rules");
    const genrules = .{
        .{ "a", "b_c", "echo output-of-a-b_c >&2; exit 3" },
        .{ "a_b", "c", "echo output-of-a_b-c >&2; exit 4" },
    };
    inline for (genrules) |g| {
        try tmp.dir.createDirPath(io, g[0]);
        try tmp.dir.writeFile(io, .{ .sub_path = g[0] ++ "/src.txt", .data = g[0] });
        try tmp.dir.writeFile(io, .{
            .sub_path = g[0] ++ "/BUILD.kdl",
            .data = "genrule \"" ++ g[1] ++ "\" {\n    srcs \"src.txt\"\n    outs \"" ++ g[1] ++ ".out\"\n    cmd \"" ++ g[2] ++ "\"\n}\n",
        });
    }

    var cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var warn: Io.Writer.Allocating = .init(gpa);
    defer warn.deinit();
    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.BuildFailed, pipeline.buildTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = &.{ "//a:b_c", "//a_b:c" },
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .max_jobs = 1,
        .diagnostic = &diag,
        .warn_writer = &warn.writer,
        .keep_going = true,
        .remote = .{ .ci_mode = true },
    }));
    var printed: Io.Writer.Allocating = .init(gpa);
    defer printed.deinit();
    try failure_report.writeMessage(io, &printed.writer, diag.get().?);
    const msg = printed.written();

    const first = std.mem.find(u8, msg, "action //a:b_c#0 failed") orelse return error.TestUnexpectedResult;
    const second = std.mem.find(u8, msg, "action //a_b:c#0 failed") orelse return error.TestUnexpectedResult;
    const first_report = msg[first..if (second > first) second else msg.len];
    const second_report = msg[second..if (first > second) first else msg.len];
    try std.testing.expect(contains(first_report, "output-of-a-b_c"));
    try std.testing.expect(!contains(first_report, "output-of-a_b-c"));
    try std.testing.expect(contains(second_report, "output-of-a_b-c"));
    try std.testing.expect(!contains(second_report, "output-of-a-b_c"));
}
