const std = @import("std");
const Io = std.Io;

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const io = b.graph.io;

    const sindri_rule = b.createModule(.{
        .root_source_file = b.path("../../../zig/sindri-rule/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const test_step = b.step("test", "Run the tests of every Zig rule");

    var rules = try Io.Dir.cwd().openDir(io, try b.root.joinString(b.allocator, ".."), .{ .iterate = true });
    defer rules.close(io);
    var it = rules.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        if (entry.name[0] == '.' or std.ascii.isUpper(entry.name[0])) continue;
        const tests = b.addTest(.{
            .name = b.dupe(entry.name[0 .. entry.name.len - ".zig".len]),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("../{s}", .{entry.name})),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "sindri_rule", .module = sindri_rule }},
            }),
        });
        test_step.dependOn(&b.addRunArtifact(tests).step);

        const stem = entry.name[0 .. entry.name.len - ".zig".len];
        const options = b.addOptions();
        options.addOption([]const u8, "fixtures", try b.root.joinString(b.allocator, b.fmt("../testdata/parity/{s}", .{stem})));
        const rule_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("../{s}", .{entry.name})),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "sindri_rule", .module = sindri_rule }},
        });
        const parity = b.addTest(.{
            .name = b.fmt("{s}-parity", .{stem}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("parity.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "sindri_rule", .module = sindri_rule },
                    .{ .name = "rule", .module = rule_module },
                    .{ .name = "options", .module = options.createModule() },
                },
            }),
        });
        const run_parity = b.addRunArtifact(parity);
        run_parity.has_side_effects = true;
        test_step.dependOn(&run_parity.step);
    }
}
