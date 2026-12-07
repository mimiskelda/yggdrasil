const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const wasmtime_prefix = b.option(
        []const u8,
        "wasmtime-prefix",
        "Prefix directory containing include/wasmtime.h and lib/libwasmtime",
    );
    const wasmtime_link = b.option(
        WasmtimeLink,
        "wasmtime-link",
        "Link libwasmtime statically (release binaries) or dynamically (default)",
    ) orelse .dynamic;
    const omit_frame_pointer: ?bool = if (b.option(bool, "frame-pointers", "Keep frame pointers (CPU profiling)") orelse false) false else null;
    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Only run tests whose name contains this string (repeatable)",
    ) orelse &.{};
    const kdl_dep = b.dependency("kdl", .{
        .target = target,
        .optimize = optimize,
    });
    const kdl_mod = kdl_dep.module("kdl");
    const curl_prebuilt = b.option(
        []const u8,
        "curl-prebuilt",
        "Link libs/zig/curl's C libraries from this install prefix of its c-libs step instead of compiling them (tests)",
    );
    const curl_dep = if (curl_prebuilt) |prefix| b.dependency("curl", .{
        .target = target,
        .optimize = optimize,
        .@"curl-prebuilt" = prefix,
    }) else b.dependency("curl", .{
        .target = target,
        .optimize = optimize,
    });
    const curl_mod = curl_dep.module("curl");

    const resolved_prefix = resolveWasmtimePrefix(b, wasmtime_prefix);
    const wasmtime_inc = b.pathJoin(&.{ resolved_prefix, "include" });
    const wasmtime_lib = b.pathJoin(&.{ resolved_prefix, "lib" });
    const wasmtime_header = b.pathJoin(&.{ wasmtime_inc, "wasmtime.h" });

    const wasmtime_tc = b.addTranslateC(.{
        .root_source_file = .{ .cwd_relative = wasmtime_header },
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    wasmtime_tc.addIncludePath(.{ .cwd_relative = wasmtime_inc });
    const wasmtime_c_mod = wasmtime_tc.createModule();

    const sindri_mod = b.addModule("sindri", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .omit_frame_pointer = omit_frame_pointer,
        .link_libc = true,
        .imports = &.{
            .{ .name = "kdl", .module = kdl_mod },
            .{ .name = "wasmtime_c", .module = wasmtime_c_mod },
            .{ .name = "curl", .module = curl_mod },
        },
    });
    linkWasmtime(sindri_mod, wasmtime_lib, wasmtime_link);
    const exe = b.addExecutable(.{
        .name = "sindri",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/main.zig"),
            .target = target,
            .optimize = optimize,
            .omit_frame_pointer = omit_frame_pointer,
            .link_libc = true,
            .imports = &.{
                .{ .name = "sindri", .module = sindri_mod },
                .{ .name = "kdl", .module = kdl_mod },
            },
        }),
    });
    linkWasmtime(exe.root_module, wasmtime_lib, wasmtime_link);
    b.installArtifact(exe);

    const run_step = b.step("run", "Run the sindri CLI");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const fixture_resolver = b.addExecutable(.{
        .name = "sync_fixture_resolver",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/engine/testdata/sync_fixture_resolver.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = .ReleaseSmall,
        }),
    });
    fixture_resolver.entry = .disabled;
    fixture_resolver.rdynamic = true;
    const fixture_files = b.addWriteFiles();
    _ = fixture_files.addCopyFile(fixture_resolver.getEmittedBin(), "sync_fixture_resolver.wasm");
    const fixture_mod = b.createModule(.{
        .root_source_file = fixture_files.add("sync_fixture_resolver.zig", "pub const wasm = @embedFile(\"sync_fixture_resolver.wasm\");\n"),
    });
    const store_fixture = b.addExecutable(.{
        .name = "store_fixture_plugin",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/engine/testdata/store_fixture_plugin.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = .ReleaseSmall,
        }),
    });
    store_fixture.entry = .disabled;
    store_fixture.rdynamic = true;
    _ = fixture_files.addCopyFile(store_fixture.getEmittedBin(), "store_fixture_plugin.wasm");
    const store_fixture_mod = b.createModule(.{
        .root_source_file = fixture_files.add("store_fixture_plugin.zig", "pub const wasm = @embedFile(\"store_fixture_plugin.wasm\");\n"),
    });
    const sindri_test_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .omit_frame_pointer = omit_frame_pointer,
        .link_libc = true,
        .imports = &.{
            .{ .name = "kdl", .module = kdl_mod },
            .{ .name = "wasmtime_c", .module = wasmtime_c_mod },
            .{ .name = "curl", .module = curl_mod },
            .{ .name = "sync_fixture_resolver", .module = fixture_mod },
            .{ .name = "store_fixture_plugin", .module = store_fixture_mod },
        },
    });
    linkWasmtime(sindri_test_mod, wasmtime_lib, wasmtime_link);
    const mod_tests = b.addTest(.{
        .root_module = sindri_test_mod,
        .filters = test_filters,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
        .filters = test_filters,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run unit and integration tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
}

fn resolveWasmtimePrefix(b: *std.Build, wasmtime_prefix: ?[]const u8) []const u8 {
    if (wasmtime_prefix) |prefix| return prefix;
    const candidates = [_][]const u8{
        "/opt/homebrew/opt/wasmtime",
        "/usr/local/opt/wasmtime",
        "/usr/local",
    };
    for (candidates) |cand| {
        const header = b.pathJoin(&.{ cand, "include", "wasmtime.h" });
        if (std.Io.Dir.accessAbsolute(b.graph.io, header, .{})) |_| {
            return cand;
        } else |_| {}
    }
    return "/opt/homebrew/opt/wasmtime";
}

const WasmtimeLink = enum { static, dynamic };

fn linkWasmtime(mod: *std.Build.Module, wasmtime_lib: []const u8, link: WasmtimeLink) void {
    switch (link) {
        .dynamic => {
            mod.addLibraryPath(.{ .cwd_relative = wasmtime_lib });
            mod.addRPath(.{ .cwd_relative = wasmtime_lib });
            mod.linkSystemLibrary("wasmtime", .{});
        },
        .static => {
            const b = mod.owner;
            mod.addObjectFile(.{ .cwd_relative = b.pathJoin(&.{ wasmtime_lib, "libwasmtime.a" }) });
            const os_tag = (mod.resolved_target orelse b.graph.host).result.os.tag;
            if (os_tag == .linux) {
                mod.linkSystemLibrary("pthread", .{});
                mod.linkSystemLibrary("dl", .{});
                mod.linkSystemLibrary("m", .{});
                mod.linkSystemLibrary("unwind", .{});
            }
        },
    }
}
