const std = @import("std");
const Io = std.Io;
const select_mod = @import("../loader/select.zig");
const pipeline = @import("pipeline.zig");
const executor = @import("executor.zig");
const wat_fixture = @import("../rule_host/wat_fixture.zig");

test "Sandbox required (SINDRI_REQUIRE_SANDBOX): a build that would run actions outside the sandbox fails with the reason instead of falling back" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"require-sandbox\"\nrules_dir \"rules\"\n" });
    try wat_fixture.writeStubRules(io, tmp.dir, "rules");
    try tmp.dir.createDirPath(io, "ok");
    try tmp.dir.writeFile(io, .{ .sub_path = "ok/src.txt", .data = "ok" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ok/BUILD.kdl", .data = "genrule \"gen\" {\n    srcs \"src.txt\"\n    outs \"gen.out\"\n    cmd \"echo ok > ok/gen.out\"\n}\n" });

    var cas = try executor.LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    var ac = try executor.ActionCache.init(io, gpa, root);
    defer ac.deinit(io);
    var probe = try executor.SandboxExecutor.init(io, gpa, root, &cas, &ac);
    defer probe.deinit(io);

    var cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var warn: Io.Writer.Allocating = .init(gpa);
    defer warn.deinit();
    var diag = pipeline.Diagnostic.init(gpa);
    defer diag.deinit();
    const opts: pipeline.BuildOptions = .{
        .workspace_root = root,
        .target_labels = &.{"//ok:gen"},
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .diagnostic = &diag,
        .warn_writer = &warn.writer,
        .remote = .{ .require_sandbox = true },
    };

    if (try probe.unsandboxedReason(io)) |reason| {
        try std.testing.expectError(error.SandboxUnavailable, pipeline.buildTarget(io, gpa, opts));
        const want = try std.fmt.allocPrint(gpa, "SINDRI_REQUIRE_SANDBOX is set, but actions cannot run in the sandbox: {s}", .{reason});
        defer gpa.free(want);
        try std.testing.expectEqualStrings(want, diag.get().?);
        try std.testing.expectEqualStrings("", warn.written());
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "sindri-out/ok/gen.out", .{}));

        var fallback_opts = opts;
        fallback_opts.remote = .{};
        var sum = try pipeline.buildTarget(io, gpa, fallback_opts);
        sum.deinit();
        try std.testing.expect(std.mem.find(u8, warn.written(), reason) != null);
    } else {
        var sum = try pipeline.buildTarget(io, gpa, opts);
        sum.deinit();
        try std.testing.expectEqualStrings("", warn.written());
    }
    const out = try tmp.dir.readFileAlloc(io, "sindri-out/ok/gen.out", gpa, .limited(64));
    defer gpa.free(out);
    try std.testing.expectEqualStrings("ok\n", out);
}
