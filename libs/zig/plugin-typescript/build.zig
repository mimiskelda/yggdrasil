const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const kdl_root = b.path("../kdl/src/root.zig");

    const mod = b.addModule("plugin_typescript", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "kdl", .module = b.createModule(.{ .root_source_file = kdl_root, .target = target, .optimize = optimize }) }},
    });

    const tests = b.addTest(.{ .root_module = mod });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const wasm = b.addExecutable(.{
        .name = "plugin-typescript",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wasm.zig"),
            .target = wasm_target,
            .optimize = optimize,
            .imports = &.{.{
                .name = "plugin_typescript",
                .module = b.createModule(.{
                    .root_source_file = b.path("src/root.zig"),
                    .target = wasm_target,
                    .optimize = optimize,
                    .imports = &.{.{ .name = "kdl", .module = b.createModule(.{ .root_source_file = kdl_root, .target = wasm_target, .optimize = optimize }) }},
                }),
            }},
        }),
    });
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    b.installArtifact(wasm);
}
