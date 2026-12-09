const std = @import("std");
const Io = std.Io;
const select_mod = @import("../loader/select.zig");
const source_cache = @import("../cas/source_cache.zig");
const pipeline = @import("pipeline.zig");
const toolchains_mod = @import("toolchains.zig");
const wat_fixture = @import("../rule_host/wat_fixture.zig");

const layers = 4;
const per_layer = 5;

fn writeLayeredWorkspace(io: Io, dir: Io.Dir) !void {
    try dir.writeFile(io, .{ .sub_path = "WORKSPACE.kdl", .data = "workspace \"profile-determinism\"\nrules_dir \"rules\"\n" });
    try wat_fixture.writeStubRules(io, dir, "rules");
    var buf: [1024]u8 = undefined;
    var path_buf: [64]u8 = undefined;
    for (0..layers) |l| for (0..per_layer) |i| {
        const pkg = try std.fmt.bufPrint(&path_buf, "l{d}/p{d}", .{ l, i });
        try dir.createDirPath(io, pkg);
        var w: Io.Writer = .fixed(&buf);
        try w.print("genrule \"gen\" {{\n    srcs \"src.txt\"\n    outs \"gen.out\"\n", .{});
        if (l > 0) {
            try w.writeAll("    deps");
            for (0..3) |k| {
                const dep = (i + k * 2) % per_layer;
                try w.print(" \"//l{d}/p{d}:gen\"", .{ l - 1, dep });
            }
            try w.writeAll("\n");
            try w.print("    cmd \"cat l{d}/p{d}/src.txt l{d}/p{d}/gen.out l{d}/p{d}/gen.out l{d}/p{d}/gen.out | cksum > l{d}/p{d}/gen.out\"\n", .{
                l, i, l - 1, i % per_layer, l - 1, (i + 2) % per_layer, l - 1, (i + 4) % per_layer, l, i,
            });
        } else {
            try w.print("    cmd \"cksum l{d}/p{d}/src.txt > l{d}/p{d}/gen.out\"\n", .{ l, i, l, i });
        }
        try w.writeAll("}\n");
        var sub_buf: [64]u8 = undefined;
        try dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&sub_buf, "{s}/BUILD.kdl", .{pkg}), .data = w.buffered() });
        try dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&sub_buf, "{s}/src.txt", .{pkg}), .data = pkg });
    };
}

fn buildCounters(io: Io, gpa: std.mem.Allocator, root: []const u8) ![]u8 {
    var cfg = select_mod.BuildConfig.init(gpa, "linux", "x86_64");
    defer cfg.deinit();
    var compiler: wat_fixture.TemplateCompiler = .{};
    var warn: Io.Writer.Allocating = .init(gpa);
    defer warn.deinit();
    var json: Io.Writer.Allocating = .init(gpa);
    defer json.deinit();

    var labels: [per_layer][]const u8 = undefined;
    var label_bufs: [per_layer][32]u8 = undefined;
    for (&labels, &label_bufs, 0..) |*l, *b, i| l.* = try std.fmt.bufPrint(b, "//l{d}/p{d}:gen", .{ layers - 1, i });

    var summary = try pipeline.buildTarget(io, gpa, .{
        .workspace_root = root,
        .target_labels = &labels,
        .config = &cfg,
        .rule_compiler = compiler.compiler(),
        .max_jobs = 4,
        .warn_writer = &warn.writer,
        .profile = .{ .json = &json.writer },
    });
    summary.deinit();

    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json.written(), .{});
    defer parsed.deinit();
    const plat = parsed.value.object.get("execution_platform").?.object;
    try std.testing.expectEqualStrings(toolchains_mod.Platform.host.os, plat.get("os").?.string);
    try std.testing.expectEqualStrings(toolchains_mod.Platform.host.arch, plat.get("arch").?.string);
    return std.json.Stringify.valueAlloc(gpa, parsed.value.object.get("counters").?, .{});
}

fn expectCounter(counters: []const u8, comptime name: []const u8, expected: i64) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, counters, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(expected, parsed.value.object.get(name).?.integer);
}

test "profile counters are identical across repeated builds from the same state" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    try writeLayeredWorkspace(io, tmp.dir);
    try io.sleep(.fromNanoseconds(@intCast(source_cache.racy_margin_ns + 100 * std.time.ns_per_ms)), .real);

    const total = layers * per_layer;

    const cold1 = try buildCounters(io, gpa, root);
    defer gpa.free(cold1);
    try tmp.dir.deleteTree(io, ".sindri");
    try tmp.dir.deleteTree(io, "sindri-out");
    const cold2 = try buildCounters(io, gpa, root);
    defer gpa.free(cold2);
    try std.testing.expectEqualStrings(cold1, cold2);
    try expectCounter(cold1, "actions_executed", total);
    try expectCounter(cold1, "files_hashed", total);
    try expectCounter(cold1, "rule_eval_misses", total);

    const warm1 = try buildCounters(io, gpa, root);
    defer gpa.free(warm1);
    const warm2 = try buildCounters(io, gpa, root);
    defer gpa.free(warm2);
    try std.testing.expectEqualStrings(warm1, warm2);
    try expectCounter(warm1, "actions_executed", 0);
    try expectCounter(warm1, "action_cache_hits", total);
    try expectCounter(warm1, "files_hashed", 0);
    try expectCounter(warm1, "rule_eval_hits", total);

    try tmp.dir.writeFile(io, .{ .sub_path = "l0/p0/src.txt", .data = "edit 1" });
    const edit1 = try buildCounters(io, gpa, root);
    defer gpa.free(edit1);
    try tmp.dir.writeFile(io, .{ .sub_path = "l0/p0/src.txt", .data = "edit 2" });
    const edit2 = try buildCounters(io, gpa, root);
    defer gpa.free(edit2);
    try std.testing.expectEqualStrings(edit1, edit2);
    try expectCounter(edit1, "files_hashed", 1);
}
