const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const rust_fixture = b.option([]const u8, "rust-fixture", "Path of the Rust fixture's static library (set by the Sindri rules)") orelse
        @panic("-Drust-fixture=<path to libstaticlib_fixture.a> is required");

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addObjectFile(.{ .cwd_relative = rust_fixture });
    if (target.result.os.tag == .linux) mod.linkSystemLibrary("unwind", .{});

    const exe = b.addExecutable(.{ .name = "staticlib-fixture", .root_module = mod });
    b.installArtifact(exe);

    const tests = b.addTest(.{ .root_module = mod });
    const test_step = b.step("test", "Run the tests against the Rust library");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
