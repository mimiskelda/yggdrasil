const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "CheckInfo", "WorkspaceInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return sr.bun.workspaceCheck(ctx, input, try sr.bun.typeCheck(ctx, try sr.bun.tsconfigArgs(ctx, input)));
}

const testing = sr.testing;

fn expected(ctx: *sr.Context, tsconfigs: []const []const u8) ![]const []const u8 {
    const steps = try ctx.concat(sr.action.Step, &.{ &.{sr.bun.workspace_install}, try sr.bun.typeCheck(ctx, tsconfigs) });
    return sr.action.render(ctx, steps, .workspace);
}

test "type-checks each tsconfig in the workspace and rejects malformed tsconfigs" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const cases = [_]struct { attrs: []const struct { []const u8, sr.Value }, tsconfigs: []const []const u8 }{
        .{ .attrs = &.{}, .tsconfigs = &.{"tsconfig.json"} },
        .{ .attrs = &.{.{ "tsconfigs", try t.strs(&.{ "tsconfig.json", "tsconfig.test.json" }) }}, .tsconfigs = &.{ "tsconfig.json", "tsconfig.test.json" } },
    };
    for (cases) |c| {
        const commands = try sr.bun.commandsOf(ctx, try t.run(@This(), try t.withAttrs(.{}, c.attrs)));
        try std.testing.expectEqual(@as(?[]const []const u8, null), commands.action);
        try std.testing.expectEqualDeep(try expected(ctx, c.tsconfigs), commands.entrypoint);
    }
    try t.expectFailure(@This(), try t.withAttrs(.{}, &.{.{ "tsconfigs", .{ .bool = true } }}), "attribute 'tsconfigs' must be a string or a list of strings");
}

test "is a workspace check" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), .{});
    try std.testing.expectEqual(@as(usize, 3), out.providers.len);
    for ([_][]const u8{ "DefaultInfo", "CheckInfo", "WorkspaceInfo" }, out.providers) |name, p| try std.testing.expectEqualStrings(name, p.name);
}
