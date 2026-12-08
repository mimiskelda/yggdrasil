const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "ZigCacheInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const step = sr.attr.stringOr(input, "step", "test");
    const archive = try sr.target.qualify(ctx, input, try ctx.print("{s}.tar.xz", .{input.name}));
    return sr.zig.target(ctx, input, .{ .step = step, .archive = archive, .install = .no_install });
}

test "zig_cache archives the global Zig cache of a build" {
    var t = sr.testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const zig_build = try sr.cmd.Cmd.init("zig").inDir("libs/zig/curl").arg(ctx, "build");
    const steps = [_]sr.action.Step{
        .{ .scratch = &.{ "HOME", "ZIG_GLOBAL_CACHE_DIR" } },
        .{ .run = try zig_build.flag(ctx, "--fetch") },
        .{ .run = try zig_build.args(ctx, &.{ .{ .lit = "test" }, .{ .lit = "--summary" }, .{ .lit = "all" } }) },
        .{ .script = .{ .lines = &.{"rm -rf \"$ZIG_GLOBAL_CACHE_DIR/tmp\""} } },
        .{ .tar = .{ .dir = "$ZIG_GLOBAL_CACHE_DIR", .archive = .{ .out = "libs/zig/curl/zig-cache.tar.xz" } } },
    };
    const out = try t.run(@This(), .{ .pkg = "libs/zig/curl", .name = "zig-cache" });
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    try std.testing.expectEqualDeep(try sr.action.render(ctx, &steps, .sandbox), out.actions[0].argv);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"libs/zig/curl/zig-cache.tar.xz"}), out.actions[0].outputs);
    try std.testing.expectEqualDeep(try sr.zig.cacheInfo(ctx, "libs/zig/curl/zig-cache.tar.xz"), out.providers[1]);
}
