const std = @import("std");

fn pluginModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, sdk: *std.Build.Module) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "kdl", .module = b.createModule(.{ .root_source_file = b.path("../kdl/src/root.zig"), .target = target, .optimize = optimize }) },
            .{ .name = "sindri_plugin", .module = sdk },
        },
    });
}

fn sdkModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("../sindri-plugin/src/root.zig"), .target = target, .optimize = optimize });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const tests = b.addTest(.{ .root_module = pluginModule(b, target, optimize, sdkModule(b, target, optimize)) });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const wasm_sdk = sdkModule(b, wasm_target, optimize);
    const wasm = b.addExecutable(.{
        .name = "plugin-typescript",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wasm.zig"),
            .target = wasm_target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "plugin_typescript", .module = pluginModule(b, wasm_target, optimize, wasm_sdk) },
                .{ .name = "sindri_plugin", .module = wasm_sdk },
            },
        }),
    });
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    b.installArtifact(wasm);
}
