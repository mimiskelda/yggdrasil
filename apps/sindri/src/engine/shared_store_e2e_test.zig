const std = @import("std");
const Io = std.Io;
const select_mod = @import("../loader/select.zig");
const pipeline = @import("pipeline.zig");
const wat_fixture = @import("../rule_host/wat_fixture.zig");

const BuildConfig = select_mod.BuildConfig;
const testing = std.testing;

const expected_out = "[A:libA]+[B:infraB]";

fn writeFixture(io: Io, dir: Io.Dir) !void {
    try dir.writeFile(io, .{
        .sub_path = "WORKSPACE.kdl",
        .data =
        \\workspace "shared-store-fixture"
        \\rules_dir "rules"
        \\visibility {
        \\    allow_deps from="libs/**" to="libs/**"
        \\}
        \\
        ,
    });
    try wat_fixture.writeStubRules(io, dir, "rules");
    try dir.createDirPath(io, "libs/a/src");
    try dir.writeFile(io, .{ .sub_path = "libs/a/src/a.txt", .data = "libA" });
    try dir.writeFile(io, .{
        .sub_path = "libs/a/BUILD.kdl",
        .data =
        \\genrule "lib" {
        \\    srcs "src/a.txt"
        \\    outs "a.built"
        \\    cmd "printf '[A:%s]' \"$(cat libs/a/src/a.txt)\" > libs/a/a.built"
        \\}
        \\
        ,
    });
    try dir.createDirPath(io, "libs/b/src");
    try dir.writeFile(io, .{ .sub_path = "libs/b/src/b.txt", .data = "infraB" });
    try dir.writeFile(io, .{
        .sub_path = "libs/b/BUILD.kdl",
        .data =
        \\genrule "out" {
        \\    srcs "src/b.txt"
        \\    deps "//libs/a:lib"
        \\    outs "b.final"
        \\    cmd "printf '%s+[B:%s]' \"$(cat libs/a/a.built)\" \"$(cat libs/b/src/b.txt)\" > libs/b/b.final"
        \\}
        \\
        ,
    });
}

fn makeRoot(io: Io, gpa: std.mem.Allocator, parent: Io.Dir, name: []const u8) ![:0]u8 {
    try parent.createDirPath(io, name);
    var dir = try parent.openDir(io, name, .{});
    defer dir.close(io);
    try writeFixture(io, dir);
    return dir.realPathFileAlloc(io, ".", gpa);
}

fn build(io: Io, gpa: std.mem.Allocator, root: []const u8, store: []const u8) !pipeline.BuildSummary {
    var cfg = BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var rules_compiler: wat_fixture.TemplateCompiler = .{};
    var warn_buf: Io.Writer.Allocating = .init(gpa);
    defer warn_buf.deinit();
    return pipeline.buildTarget(io, gpa, .{
        .workspace_root = root,
        .store_root = store,
        .target_labels = &.{"//libs/b:out"},
        .config = &cfg,
        .rule_compiler = rules_compiler.compiler(),
        .max_jobs = 2,
        .warn_writer = &warn_buf.writer,
    });
}

fn expectOutput(io: Io, gpa: std.mem.Allocator, root: []const u8) !void {
    var dir = try Io.Dir.openDirAbsolute(io, root, .{});
    defer dir.close(io);
    const out = try dir.readFileAlloc(io, "sindri-out/libs/b/b.final", gpa, .limited(4096));
    defer gpa.free(out);
    try testing.expectEqualStrings(expected_out, out);
}

test "a second workspace root at another path is served from the shared store" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "store");
    const store = try tmp.dir.realPathFileAlloc(io, "store", gpa);
    defer gpa.free(store);
    const first = try makeRoot(io, gpa, tmp.dir, "first");
    defer gpa.free(first);
    const second = try makeRoot(io, gpa, tmp.dir, "worktrees/another-branch/second");
    defer gpa.free(second);

    var cold = try build(io, gpa, first, store);
    defer cold.deinit();
    try testing.expectEqual(@as(usize, 2), cold.stats.executed);
    try testing.expect(cold.rule_stats.eval_misses > 0);
    try expectOutput(io, gpa, first);

    var warm = try build(io, gpa, second, store);
    defer warm.deinit();
    try testing.expectEqual(@as(usize, 2), warm.stats.total_actions);
    try testing.expectEqual(@as(usize, 0), warm.stats.executed);
    try testing.expectEqual(@as(usize, 2), warm.stats.cache_hits);
    try testing.expectEqual(@as(usize, 0), warm.rule_stats.compile_misses);
    try testing.expectEqual(@as(usize, 0), warm.rule_stats.eval_misses);
    try expectOutput(io, gpa, second);

    var second_dir = try Io.Dir.openDirAbsolute(io, second, .{});
    defer second_dir.close(io);
    try testing.expectError(error.FileNotFound, second_dir.statFile(io, ".sindri/cas", .{}));
    try testing.expectError(error.FileNotFound, second_dir.statFile(io, ".sindri/cache/eval", .{}));

    try second_dir.writeFile(io, .{ .sub_path = "libs/b/src/b.txt", .data = "changed" });
    var changed = try build(io, gpa, second, store);
    defer changed.deinit();
    try testing.expectEqual(@as(usize, 1), changed.stats.executed);
    try testing.expectEqual(@as(usize, 1), changed.stats.cache_hits);
}

test "concurrent builds from several workspace roots share one store" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "store");
    const store = try tmp.dir.realPathFileAlloc(io, "store", gpa);
    defer gpa.free(store);

    const n = 4;
    var roots: [n][:0]u8 = undefined;
    for (&roots, 0..) |*r, i| {
        var name_buf: [16]u8 = undefined;
        r.* = try makeRoot(io, gpa, tmp.dir, try std.fmt.bufPrint(&name_buf, "root-{d}", .{i}));
    }
    defer for (roots) |r| gpa.free(r);

    const Worker = struct {
        root: []const u8,
        store: []const u8,
        err: ?anyerror = null,
        fn run(w: *@This()) void {
            var s = build(testing.io, testing.allocator, w.root, w.store) catch |e| {
                if (@errorReturnTrace()) |t| std.debug.dumpErrorReturnTrace(t);
                w.err = e;
                return;
            };
            s.deinit();
            expectOutput(testing.io, testing.allocator, w.root) catch |e| {
                w.err = e;
            };
        }
    };
    var workers: [n]Worker = undefined;
    var threads: [n]std.Thread = undefined;
    for (&workers, &threads, roots) |*w, *t, r| {
        w.* = .{ .root = r, .store = store };
        t.* = try std.Thread.spawn(.{}, Worker.run, .{w});
    }
    for (threads) |t| t.join();
    for (workers) |w| if (w.err) |e| {
        std.debug.print("build in {s} failed: {s}\n", .{ w.root, @errorName(e) });
        return e;
    };

    var tmp_dir = try tmp.dir.openDir(io, "store/cas/tmp", .{ .iterate = true });
    defer tmp_dir.close(io);
    var it = tmp_dir.iterate();
    try testing.expect(try it.next(io) == null);

    const late = try makeRoot(io, gpa, tmp.dir, "late");
    defer gpa.free(late);
    var warm = try build(io, gpa, late, store);
    defer warm.deinit();
    try testing.expectEqual(@as(usize, 0), warm.stats.executed);
    try testing.expectEqual(@as(usize, 2), warm.stats.cache_hits);
    try expectOutput(io, gpa, late);
}
