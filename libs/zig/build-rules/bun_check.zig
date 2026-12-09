const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try sr.attr.reject(ctx, input, "hermetic", "`bun_check` is always a cached action; use `bun_check_workspace` to type-check the workspace");
    const steps = try sr.bun.typeCheck(ctx, try sr.bun.tsconfigArgs(ctx, input));
    return sr.target.asCheck(ctx, try sr.bun.cachedTarget(ctx, input, .{ .steps = steps, .install = true }));
}

const testing = sr.testing;

fn expected(ctx: *sr.Context, tsconfigs: []const []const u8) ![]const []const u8 {
    const steps = try ctx.concat(sr.action.Step, &.{ try sr.bun.actionPrelude(ctx, true), try sr.bun.typeCheck(ctx, tsconfigs) });
    return sr.action.render(ctx, steps, .sandbox);
}

test "type-checks each tsconfig in a cached action and rejects hermetic and malformed tsconfigs" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const cases = [_]struct { attrs: []const struct { []const u8, sr.Value }, tsconfigs: []const []const u8 }{
        .{ .attrs = &.{}, .tsconfigs = &.{"tsconfig.json"} },
        .{ .attrs = &.{.{ "tsconfigs", try t.strs(&.{ "tsconfig.json", "tsconfig.test.json" }) }}, .tsconfigs = &.{ "tsconfig.json", "tsconfig.test.json" } },
    };
    for (cases) |c| {
        const commands = try sr.bun.commandsOf(ctx, try t.run(@This(), try t.withAttrs(.{}, c.attrs)));
        try std.testing.expectEqualDeep(@as(?[]const []const u8, try expected(ctx, c.tsconfigs)), commands.action);
    }
    try t.expectFailure(@This(), try t.withAttrs(.{}, &.{.{ "hermetic", .{ .bool = false } }}), "`bun_check` is always a cached action; use `bun_check_workspace` to type-check the workspace");
    try t.expectFailure(@This(), try t.withAttrs(.{}, &.{.{ "tsconfigs", .{ .bool = true } }}), "attribute 'tsconfigs' must be a string or a list of strings");
}

test "installs the packages offline in the sandbox" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), .{});
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const act = out.actions[0];
    try std.testing.expectEqual(@as(usize, 0), act.platform_properties.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "bun", "bun_packages" }), act.toolchains);
}

test "is a check" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), .{});
    try std.testing.expectEqual(@as(usize, 2), out.providers.len);
    for ([_][]const u8{ "DefaultInfo", "CheckInfo" }, out.providers) |name, p| try std.testing.expectEqualStrings(name, p.name);
}
