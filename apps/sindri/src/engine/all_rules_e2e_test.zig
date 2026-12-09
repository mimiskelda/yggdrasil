const std = @import("std");
const Io = std.Io;
const select_mod = @import("../loader/select.zig");
const pipeline = @import("pipeline.zig");
const rule_cache = @import("../rule_host/rule_cache.zig");
const wat_fixture = @import("../rule_host/wat_fixture.zig");

const testing = std.testing;

fn writeWorkspace(io: Io, dir: Io.Dir) !void {
    try dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"all-rules\"\nrules_dir \"rules\"\n" });
    try wat_fixture.writeStubRules(io, dir, "rules");
    try dir.writeFile(io, .{ .sub_path = "rules/unused.zig", .data = comptime wat_fixture.declared("\"DefaultInfo\"", wat_fixture.stack_run_template) ++ "\n\n" });
    try dir.writeFile(io, .{ .sub_path = "rules/README.md", .data = "rules\n" });
    try dir.createDirPath(io, "a");
    try dir.writeFile(io, .{ .sub_path = "a/src.txt", .data = "a" });
    try dir.writeFile(io, .{
        .sub_path = "a/BUILD.kdl",
        .data = "genrule \"gen\" {\n    srcs \"src.txt\"\n    outs \"gen.out\"\n    cmd \"cat a/src.txt > a/gen.out\"\n}\n",
    });
}

const FailingCompiler = struct {
    inner: wat_fixture.TemplateCompiler = .{},
    compiled: std.ArrayList([]const u8) = .empty,
    mutex: std.Io.Mutex = .init,

    fn compiler(self: *FailingCompiler) rule_cache.RuleCompiler {
        return .{ .ctx = self, .compileFn = compile };
    }

    fn deinit(self: *FailingCompiler) void {
        for (self.compiled.items) |name| testing.allocator.free(name);
        self.compiled.deinit(testing.allocator);
    }

    fn compile(ctx: *anyopaque, io: Io, allocator: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        const self: *FailingCompiler = @ptrCast(@alignCast(ctx));
        {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);
            try self.compiled.append(testing.allocator, try testing.allocator.dupe(u8, Io.Dir.path.basename(path)));
        }
        if (std.mem.endsWith(u8, path, "/broken.zig")) return error.ZigCompileFailed;
        return self.inner.compiler().compileFn(&self.inner, io, allocator, path);
    }

    fn didCompile(self: *const FailingCompiler, name: []const u8) bool {
        for (self.compiled.items) |n| if (std.mem.eql(u8, n, name)) return true;
        return false;
    }
};

fn build(io: Io, root: []const u8, labels: []const []const u8, compiler: *FailingCompiler) !pipeline.BuildSummary {
    const gpa = testing.allocator;
    var cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var warn: Io.Writer.Allocating = .init(gpa);
    defer warn.deinit();
    return pipeline.buildTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = labels,
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .max_jobs = 2,
        .warn_writer = &warn.writer,
        .all_rules = true,
    });
}

test "build --all-rules with no target compiles every rule, unused ones included, and builds nothing" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try writeWorkspace(io, tmp.dir);

    var compiler: FailingCompiler = .{};
    defer compiler.deinit();
    var summary = try build(io, root, &.{}, &compiler);
    defer summary.deinit();
    try testing.expectEqual(@as(usize, 0), summary.root_labels.len);
    try testing.expectEqual(@as(usize, 0), summary.stats.total_actions);
    try testing.expectEqual(@as(usize, 3), summary.rules_compiled);
    try testing.expectEqual(@as(usize, 3), compiler.compiled.items.len);
    for ([_][]const u8{ "genrule.zig", "stack_run.zig", "unused.zig" }) |name| try testing.expect(compiler.didCompile(name));
}

test "build --all-rules builds the selection and compiles the rules it does not use" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try writeWorkspace(io, tmp.dir);

    var compiler: FailingCompiler = .{};
    defer compiler.deinit();
    var summary = try build(io, root, &.{"//a:gen"}, &compiler);
    defer summary.deinit();
    try testing.expectEqual(@as(usize, 1), summary.root_labels.len);
    try testing.expectEqual(@as(usize, 3), summary.rules_compiled);
    try testing.expect(compiler.didCompile("unused.zig"));
    const out = try tmp.dir.readFileAlloc(io, "sindri-out/a/gen.out", gpa, .limited(64));
    defer gpa.free(out);
    try testing.expectEqualStrings("a", out);
}

test "build --all-rules fails when a rule no target uses does not compile" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try writeWorkspace(io, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "rules/broken.zig", .data = "pub fn broken() void {}\n" });

    var compiler: FailingCompiler = .{};
    defer compiler.deinit();
    try testing.expectError(error.ZigCompileFailed, build(io, root, &.{"//a:gen"}, &compiler));
    try testing.expect(compiler.didCompile("broken.zig"));
}
