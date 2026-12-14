const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const libc = b.option(bool, "libc", "Link libc and call it") orelse false;
    const options = b.addOptions();
    options.addOption(bool, "libc", libc);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = if (libc) true else null,
    });
    mod.addOptions("build_options", options);

    const exe = b.addExecutable(.{ .name = "cross-fixture", .root_module = mod });
    b.installArtifact(exe);

    const tests = b.addTest(.{ .root_module = mod });
    const test_step = b.step("test", "Run the fixture's tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
