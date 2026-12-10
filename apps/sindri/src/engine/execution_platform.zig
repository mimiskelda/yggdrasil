const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const workspace_mod = @import("../loader/workspace.zig");
const toolchains_mod = @import("toolchain_key.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");
const ir = @import("../ir/ir.zig");
const Diagnostic = diagnostic.Diagnostic;

pub const Platform = toolchains_mod.Platform;
pub const ExecutionPlatform = workspace_mod.ExecutionPlatform;

pub const Error = error{RemotePlatformNotOffered} || Allocator.Error;

pub const Executor = union(enum) {
    local,
    remote: struct {
        declared: []const ExecutionPlatform = &.{},
        flag: ?Platform = null,
    },
};

pub const Selection = struct {
    offered: []const ExecutionPlatform,
    chosen: ?ExecutionPlatform,

    pub fn platform(self: Selection) ?Platform {
        const c = self.chosen orelse return null;
        return .{ .os = c.os, .arch = c.arch };
    }
};

const host_entry: ExecutionPlatform = .{ .os = Platform.host.os, .arch = Platform.host.arch };

fn eql(p: ExecutionPlatform, os: []const u8, arch: []const u8) bool {
    return std.mem.eql(u8, p.os, os) and std.mem.eql(u8, p.arch, arch);
}

pub fn offered(a: Allocator, executor: Executor, diag: ?*Diagnostic) Error![]const ExecutionPlatform {
    const remote = switch (executor) {
        .local => return try a.dupe(ExecutionPlatform, &.{host_entry}),
        .remote => |r| r,
    };
    if (remote.declared.len == 0) {
        const f = remote.flag orelse return &.{};
        return try a.dupe(ExecutionPlatform, &.{.{ .os = f.os, .arch = f.arch }});
    }
    const f = remote.flag orelse return try a.dupe(ExecutionPlatform, remote.declared);
    for (remote.declared) |p| {
        if (eql(p, f.os, f.arch)) return try a.dupe(ExecutionPlatform, &.{p});
    }
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(a);
    for (remote.declared, 0..) |p, i| try names.print(a, "{s}{s}-{s}", .{ if (i == 0) "" else ", ", p.os, p.arch });
    diagnostic.report(diag, "--remote-platform={s}-{s} is not a platform of the WORKSPACE.kdl execution block (it declares {s})", .{ f.os, f.arch, names.items });
    return error.RemotePlatformNotOffered;
}

pub fn choose(offer: []const ExecutionPlatform, target: Platform) ?ExecutionPlatform {
    for (offer) |p| {
        if (eql(p, target.os, target.arch)) return p;
    }
    return if (offer.len > 0) offer[0] else null;
}

pub fn select(a: Allocator, executor: Executor, target: Platform, diag: ?*Diagnostic) Error!Selection {
    const offer = try offered(a, executor, diag);
    return .{ .offered = offer, .chosen = choose(offer, target) };
}

pub fn runsTarget(sel: Selection, target: Platform) bool {
    const c = sel.chosen orelse return false;
    return eql(c, target.os, target.arch);
}

pub const Incompatible = struct {
    actions: []const []const u8 = &.{},
    run_steps: []const []const u8 = &.{},

    pub fn any(self: Incompatible) bool {
        return self.actions.len > 0 or self.run_steps.len > 0;
    }
};

pub fn writeIncompatible(w: *Io.Writer, inc: Incompatible, target: Platform, sel: Selection, host: Platform) Io.Writer.Error!void {
    if (inc.actions.len > 0) {
        try writeWhy(w, inc.actions, target, sel);
        try w.writeByte('\n');
        for (inc.actions) |t| try w.print("  {s} (needs {s}-{s})\n", .{ t, target.os, target.arch });
    }
    if (inc.run_steps.len > 0) {
        try writeRunWhy(w, inc.run_steps, target, host);
        try w.writeByte('\n');
        for (inc.run_steps) |t| try w.print("  {s} (its run step needs {s}-{s})\n", .{ t, target.os, target.arch });
    }
    try w.writeAll("Nothing was run. ");
    if (inc.actions.len == 0) {
        try w.writeAll("Run steps always run on the host, so build for the host (no --os/--arch) to run them");
    } else {
        try w.print("Choose a target platform the executor offers with --os/--arch{s}, use an executor that offers {s}-{s}", .{
            if (inc.run_steps.len > 0) " (the host, for the run steps)" else "",
            target.os,
            target.arch,
        });
    }
    try w.writeAll(", or pass --skip-incompatible to skip these targets and what depends on them.");
}

pub fn writeSkipNotice(w: *Io.Writer, inc: Incompatible, target: Platform, sel: Selection, host: Platform) Io.Writer.Error!void {
    try w.writeAll("--skip-incompatible: skipping ");
    if (inc.actions.len > 0) {
        try writeWhy(w, inc.actions, target, sel);
        try w.writeByte(' ');
        try writeList(w, inc.actions);
        if (inc.run_steps.len > 0) try w.writeAll("; ");
    }
    if (inc.run_steps.len > 0) {
        try writeRunWhy(w, inc.run_steps, target, host);
        try w.writeByte(' ');
        try writeList(w, inc.run_steps);
    }
    try w.writeAll(", and what depends on them\n");
}

fn writeList(w: *Io.Writer, targets: []const []const u8) Io.Writer.Error!void {
    for (targets, 0..) |t, i| try w.print("{s}{s}", .{ if (i == 0) "" else ", ", t });
}

fn writeRunWhy(w: *Io.Writer, targets: []const []const u8, target: Platform, host: Platform) Io.Writer.Error!void {
    try w.print("{d} {s} must run on the target platform {s}-{s}, but run steps run on the host, {s}-{s}:", .{
        targets.len,
        if (targets.len == 1) "target whose run step" else "targets whose run steps",
        target.os,
        target.arch,
        host.os,
        host.arch,
    });
}

fn writeWhy(w: *Io.Writer, targets: []const []const u8, target: Platform, sel: Selection) Io.Writer.Error!void {
    try w.print("{d} {s} that must run on the target platform {s}-{s}, ", .{
        targets.len,
        if (targets.len == 1) "target" else "targets",
        target.os,
        target.arch,
    });
    if (sel.chosen) |c| {
        try w.print("but this build executes on {s}-{s} (offered: ", .{ c.os, c.arch });
        for (sel.offered, 0..) |p, i| try w.print("{s}{s}-{s}", .{ if (i == 0) "" else ", ", p.os, p.arch });
        try w.writeAll("):");
    } else {
        try w.writeAll("but the remote executor offers no platform (declare an `execution` block in WORKSPACE.kdl or pass --remote-platform):");
    }
}

pub fn checkProperties(platform: ExecutionPlatform, action: []const ir.Property, label: []const u8, diag: ?*Diagnostic) error{PlatformPropertyConflict}!void {
    for (platform.properties) |pp| {
        for (action) |ap| {
            if (!std.mem.eql(u8, pp.name, ap.key) or std.mem.eql(u8, pp.value, ap.value)) continue;
            diagnostic.report(diag, "{s}: platform property \"{s}\" is \"{s}\" on an action but \"{s}\" on the execution platform {s}-{s} (WORKSPACE.kdl execution block)", .{ label, ap.key, ap.value, pp.value, platform.os, platform.arch });
            return error.PlatformPropertyConflict;
        }
    }
}

const testing = std.testing;

const linux_x64: ExecutionPlatform = .{ .os = "linux", .arch = "x86_64", .properties = &.{.{ .name = "ISA", .value = "x86-64" }} };
const linux_arm: ExecutionPlatform = .{ .os = "linux", .arch = "aarch64", .properties = &.{.{ .name = "ISA", .value = "aarch64" }} };
const block = [_]ExecutionPlatform{ linux_x64, linux_arm };
const linux_host: Platform = .{ .os = "linux", .arch = "x86_64" };
const mac_host: Platform = .{ .os = "macos", .arch = "aarch64" };

fn expectChosen(want: ?ExecutionPlatform, sel: Selection) !void {
    if (want) |w| {
        const got = sel.chosen orelse return error.TestExpectedChosen;
        try testing.expectEqualStrings(w.os, got.os);
        try testing.expectEqualStrings(w.arch, got.arch);
        try testing.expectEqual(w.properties.len, got.properties.len);
        for (w.properties, got.properties) |wp, gp| {
            try testing.expectEqualStrings(wp.name, gp.name);
            try testing.expectEqualStrings(wp.value, gp.value);
        }
    } else try testing.expectEqual(@as(?ExecutionPlatform, null), sel.chosen);
}

test "local execution always runs on the host, whatever the target" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Platform{ Platform.host, .{ .os = "plan9", .arch = "mips" } }) |target| {
        const sel = try select(a, .local, target, null);
        try testing.expectEqual(@as(usize, 1), sel.offered.len);
        try expectChosen(host_entry, sel);
    }
}

test "a remote executor runs on the target platform when its block offers it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sel = try select(a, .{ .remote = .{ .declared = &block } }, .{ .os = "linux", .arch = "aarch64" }, null);
    try testing.expectEqual(@as(usize, 2), sel.offered.len);
    try expectChosen(linux_arm, sel);
}

test "a remote executor that does not offer the target runs on its first declared platform" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectChosen(linux_x64, try select(a, .{ .remote = .{ .declared = &block } }, .{ .os = "macos", .arch = "aarch64" }, null));
    const reversed = [_]ExecutionPlatform{ linux_arm, linux_x64 };
    try expectChosen(linux_arm, try select(a, .{ .remote = .{ .declared = &reversed } }, .{ .os = "macos", .arch = "aarch64" }, null));
}

test "--remote-platform alone is the only offer, with no properties, whatever the target" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const flag: Platform = .{ .os = "linux", .arch = "riscv64" };
    for ([_]Platform{ Platform.host, flag }) |target| {
        const sel = try select(a, .{ .remote = .{ .flag = flag } }, target, null);
        try testing.expectEqual(@as(usize, 1), sel.offered.len);
        try expectChosen(.{ .os = "linux", .arch = "riscv64" }, sel);
    }
}

test "--remote-platform with a block restricts the offer to the entry it names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sel = try select(a, .{ .remote = .{ .declared = &block, .flag = .{ .os = "linux", .arch = "aarch64" } } }, .{ .os = "linux", .arch = "x86_64" }, null);
    try testing.expectEqual(@as(usize, 1), sel.offered.len);
    try expectChosen(linux_arm, sel);
}

test "--remote-platform naming no entry of the block is an error listing the block" {
    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.RemotePlatformNotOffered, select(arena.allocator(), .{ .remote = .{ .declared = &block, .flag = .{ .os = "linux", .arch = "riscv64" } } }, Platform.host, &diag));
    try testing.expectEqualStrings("--remote-platform=linux-riscv64 is not a platform of the WORKSPACE.kdl execution block (it declares linux-x86_64, linux-aarch64)", diag.get().?);
}

test "a remote executor with neither a block nor --remote-platform offers nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const sel = try select(arena.allocator(), .{ .remote = .{} }, Platform.host, null);
    try testing.expectEqual(@as(usize, 0), sel.offered.len);
    try expectChosen(null, sel);
    try testing.expectEqual(@as(?Platform, null), sel.platform());
}

test "runsTarget holds only when the chosen platform is the target platform" {
    const sel: Selection = .{ .offered = &block, .chosen = linux_arm };
    try testing.expect(runsTarget(sel, .{ .os = "linux", .arch = "aarch64" }));
    try testing.expect(!runsTarget(sel, .{ .os = "linux", .arch = "x86_64" }));
    try testing.expect(!runsTarget(.{ .offered = &.{}, .chosen = null }, Platform.host));
}

test "writeIncompatible lists every target with the platform it needs, the offer and the fixes" {
    var buf: Io.Writer.Allocating = .init(testing.allocator);
    defer buf.deinit();
    try writeIncompatible(&buf.writer, .{ .actions = &.{ "//a:native", "//b:test" } }, .{ .os = "macos", .arch = "aarch64" }, .{ .offered = &block, .chosen = linux_x64 }, linux_host);
    try testing.expectEqualStrings(
        \\2 targets that must run on the target platform macos-aarch64, but this build executes on linux-x86_64 (offered: linux-x86_64, linux-aarch64):
        \\  //a:native (needs macos-aarch64)
        \\  //b:test (needs macos-aarch64)
        \\Nothing was run. Choose a target platform the executor offers with --os/--arch, use an executor that offers macos-aarch64, or pass --skip-incompatible to skip these targets and what depends on them.
    , buf.written());
}

test "writeSkipNotice names the skipped targets on one line, and an empty offer says so" {
    var buf: Io.Writer.Allocating = .init(testing.allocator);
    defer buf.deinit();
    try writeSkipNotice(&buf.writer, .{ .actions = &.{"//a:native"} }, .{ .os = "linux", .arch = "x86_64" }, .{ .offered = &.{}, .chosen = null }, linux_host);
    try testing.expectEqualStrings(
        "--skip-incompatible: skipping 1 target that must run on the target platform linux-x86_64, but the remote executor offers no platform (declare an `execution` block in WORKSPACE.kdl or pass --remote-platform): //a:native, and what depends on them\n",
        buf.written(),
    );
}

test "an action may repeat a platform property with the same value, but not set another" {
    try checkProperties(linux_x64, &.{ .{ .key = "ISA", .value = "x86-64" }, .{ .key = "requires-network", .value = "true" } }, "//a:b", null);
    try checkProperties(.{ .os = "linux", .arch = "x86_64" }, &.{.{ .key = "ISA", .value = "aarch64" }}, "//a:b", null);

    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.PlatformPropertyConflict, checkProperties(linux_x64, &.{.{ .key = "ISA", .value = "aarch64" }}, "//a:b", &diag));
    const msg = diag.get().?;
    for ([_][]const u8{ "//a:b", "\"ISA\"", "\"aarch64\"", "\"x86-64\"", "linux-x86_64" }) |part| {
        try testing.expect(std.mem.find(u8, msg, part) != null);
    }
}

test "writeIncompatible names run steps, which run on the host, apart from actions" {
    var buf: Io.Writer.Allocating = .init(testing.allocator);
    defer buf.deinit();
    const arm: Platform = .{ .os = "linux", .arch = "aarch64" };
    const remote: Selection = .{ .offered = &block, .chosen = linux_arm };
    try writeIncompatible(&buf.writer, .{ .run_steps = &.{"//apps/regent:smoke-version"} }, arm, remote, mac_host);
    try testing.expectEqualStrings(
        \\1 target whose run step must run on the target platform linux-aarch64, but run steps run on the host, macos-aarch64:
        \\  //apps/regent:smoke-version (its run step needs linux-aarch64)
        \\Nothing was run. Run steps always run on the host, so build for the host (no --os/--arch) to run them, or pass --skip-incompatible to skip these targets and what depends on them.
    , buf.written());

    buf.clearRetainingCapacity();
    const local: Selection = .{ .offered = &.{.{ .os = "macos", .arch = "aarch64" }}, .chosen = .{ .os = "macos", .arch = "aarch64" } };
    try writeIncompatible(&buf.writer, .{ .actions = &.{"//a:native"}, .run_steps = &.{ "//b:smoke", "//c:smoke" } }, arm, local, mac_host);
    try testing.expectEqualStrings(
        \\1 target that must run on the target platform linux-aarch64, but this build executes on macos-aarch64 (offered: macos-aarch64):
        \\  //a:native (needs linux-aarch64)
        \\2 targets whose run steps must run on the target platform linux-aarch64, but run steps run on the host, macos-aarch64:
        \\  //b:smoke (its run step needs linux-aarch64)
        \\  //c:smoke (its run step needs linux-aarch64)
        \\Nothing was run. Choose a target platform the executor offers with --os/--arch (the host, for the run steps), use an executor that offers linux-aarch64, or pass --skip-incompatible to skip these targets and what depends on them.
    , buf.written());
}

test "writeSkipNotice names skipped run steps after skipped actions, on one line" {
    var buf: Io.Writer.Allocating = .init(testing.allocator);
    defer buf.deinit();
    const arm: Platform = .{ .os = "linux", .arch = "aarch64" };
    try writeSkipNotice(&buf.writer, .{ .actions = &.{"//a:native"}, .run_steps = &.{"//b:smoke"} }, arm, .{ .offered = &block, .chosen = linux_x64 }, mac_host);
    try testing.expectEqualStrings(
        "--skip-incompatible: skipping 1 target that must run on the target platform linux-aarch64, but this build executes on linux-x86_64 (offered: linux-x86_64, linux-aarch64): //a:native; " ++
            "1 target whose run step must run on the target platform linux-aarch64, but run steps run on the host, macos-aarch64: //b:smoke, and what depends on them\n",
        buf.written(),
    );
}
