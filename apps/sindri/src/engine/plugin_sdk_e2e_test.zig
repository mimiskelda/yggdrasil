const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const plugin = @import("plugin.zig");
const wasm_host = @import("../rule_host/wasm_host.zig");

const fixture_source =
    \\const std = @import("std");
    \\const sdk = @import("sindri_plugin");
    \\
    \\pub const panic = sdk.wasm.panic;
    \\
    \\fn handshake(_: std.mem.Allocator, input: []const u8) std.mem.Allocator.Error![]const u8 {
    \\    if (input.len > 0) @panic("fixture plugin panicked");
    \\    return input;
    \\}
    \\
    \\comptime {
    \\    sdk.wasm.exportPlugin("panic fixture", .{ .plugin = handshake });
    \\}
    \\
;

fn findRepoFile(io: Io, gpa: Allocator, rel: []const u8) !?[]u8 {
    const start = try Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
    defer gpa.free(start);
    var dir: []const u8 = start;
    while (true) {
        const candidate = try Io.Dir.path.join(gpa, &.{ dir, rel });
        if (Io.Dir.accessAbsolute(io, candidate, .{})) |_| return candidate else |_| gpa.free(candidate);
        const parent = Io.Dir.path.dirname(dir) orelse return null;
        if (parent.len == dir.len) return null;
        dir = parent;
    }
}

test "a plugin built on sindri-plugin reports its panic message instead of a bare trap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const library = try findRepoFile(io, a, "libs/zig/sindri-plugin/src/root.zig") orelse return error.SkipZigTest;
    const zig_env = std.c.getenv("SINDRI_ZIG");
    const zig: []const u8 = if (zig_env) |z| (if (std.mem.span(z).len > 0) std.mem.span(z) else "zig") else "zig";

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "fixture.zig", .data = fixture_source });
    const res = std.process.run(a, io, .{
        .argv = &.{
            zig,                                                               "build-exe",     "-target",                                                    "wasm32-freestanding",
            "-O",                                                              "ReleaseSmall",  "-fno-entry",                                                 "-rdynamic",
            "--dep",                                                           "sindri_plugin", try std.fmt.allocPrint(a, "-Mroot={s}/fixture.zig", .{root}), try std.fmt.allocPrint(a, "-Msindri_plugin={s}", .{library}),
            try std.fmt.allocPrint(a, "-femit-bin={s}/fixture.wasm", .{root}), "--cache-dir",   try std.fmt.allocPrint(a, "{s}/cache", .{root}),
        },
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    if (!res.term.success()) {
        std.debug.print("{s}\n", .{res.stderr});
        return error.ZigCompileFailed;
    }
    const wasm = try tmp.dir.readFileAlloc(io, "fixture.wasm", a, .unlimited);

    var host = try wasm_host.WasmHost.init(std.testing.allocator);
    defer host.deinit();
    var diag = plugin.Diagnostic.init(std.testing.allocator);
    defer diag.deinit();
    try std.testing.expectError(error.GuestFailed, plugin.query(a, &host, try host.moduleFor(wasm, null), "panic", &diag));
    try std.testing.expectEqualStrings("plugin \"panic\": sindri_plugin failed: fixture plugin panicked", diag.get().?);
}
