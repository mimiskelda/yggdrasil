const std = @import("std");
const sr = @import("sindri_rule");
const rust = sr.rust;

pub const declared_providers = .{ "DefaultInfo", "ZigCcRuntimeInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const dir = try sr.target.qualify(ctx, input, input.name);
    const actions = try ctx.arena.alloc(sr.Action, rust.cargo_targets.len);
    var archives: std.ArrayList([]const u8) = .empty;
    for (rust.cargo_targets, actions) |t, *a| {
        a.* = try runtimeAction(ctx, t.rust, try ctx.print("{s}/{s}.tar", .{ dir, t.rust }));
        try archives.appendSlice(ctx.arena, a.outputs);
    }
    return .{
        .depsets = try ctx.list(sr.DepsetDecl, &.{ try sr.target.inputsDepset(ctx, input), .{ .generated = archives.items } }),
        .actions = actions,
        .providers = try ctx.list(sr.Provider, &.{ try sr.target.defaultInfo(ctx, 1), try rust.runtimeProvider(ctx, dir) }),
    };
}

fn runtimeAction(ctx: *sr.Context, triple: []const u8, archive: []const u8) sr.Error!sr.Action {
    var a = try sr.action.Action.init(0).steps(ctx, try rust.runtimeSteps(ctx, triple, archive));
    a = try a.toolchains(ctx, &.{ "rust", "zig" });
    a = try a.env(ctx, rust.zig_cache_epoch.key, rust.zig_cache_epoch.value);
    return a.build(ctx);
}

test "zig_cc_runtime builds one runtime archive per Cargo target" {
    var t = sr.testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try t.run(@This(), .{ .name = "zig-cc-runtime" });
    try std.testing.expect(out.run_spec == null);
    try std.testing.expectEqual(rust.cargo_targets.len, out.actions.len);
    for (rust.cargo_targets, out.actions, out.depsets[1].generated) |target, a, generated| {
        const archive = try ctx.print("zig-cc-runtime/{s}.tar", .{target.rust});
        try std.testing.expectEqualDeep(try sr.action.render(ctx, try rust.runtimeSteps(ctx, target.rust, archive), .sandbox), a.argv);
        try std.testing.expectEqualDeep(@as([]const []const u8, &.{archive}), a.outputs);
        try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "rust", "zig" }), a.toolchains);
        try std.testing.expectEqualDeep(@as([]const sr.EnvVar, &.{ .{ .key = "PATH", .value = "/usr/bin:/bin" }, rust.zig_cache_epoch }), a.env);
        try std.testing.expectEqualStrings(archive, generated);
    }
    try std.testing.expectEqualDeep(@as([]const sr.Provider, &.{ try sr.target.defaultInfo(ctx, 1), try rust.runtimeProvider(ctx, "zig-cc-runtime") }), out.providers);
    try std.testing.expectEqualStrings("zig-cc-runtime", try rust.zigCcRuntime(ctx, .{ .deps = &.{.{ .label = "//:zig-cc-runtime", .providers = out.providers }} }));
}
