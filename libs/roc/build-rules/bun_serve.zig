const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "ServeInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return sr.target.withMarker(ctx, try sr.bun.scriptOrEntryTarget(ctx, input), "ServeInfo");
}

const testing = sr.testing;

fn contains(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |h| if (std.mem.eql(u8, h, needle)) return true;
    return false;
}

test "serves the entry point with the extra environment and the ServeInfo marker" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try t.withAttrs(.{ .pkg = "apps/draupnir" }, &.{ .{ "entry_point", testing.str("tools/dev.ts") }, .{ "pass_through_env", testing.str("PORT") } }));
    const spec = out.run_spec.?;
    try std.testing.expectEqual(@as(usize, 4), spec.entrypoint.len);
    try std.testing.expectEqualStrings("/bin/sh", spec.entrypoint[0]);
    try std.testing.expect(contains(spec.pass_through_env, "PORT"));
    try std.testing.expect(std.mem.endsWith(u8, spec.entrypoint[2], "\nexec 'bun' 'apps/draupnir/tools/dev.ts' \"$@\""));
    try std.testing.expectEqual(@as(usize, 2), out.providers.len);
    try std.testing.expectEqualStrings("ServeInfo", out.providers[1].name);
}

test "a package_name builds the package's dependencies first" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try t.withAttrs(.{ .pkg = "apps/heimdall" }, &.{ .{ "entry_point", testing.str("cli.ts") }, .{ "package_name", testing.str("@mimiskelda/heimdall") } }));
    try std.testing.expect(std.mem.indexOf(u8, out.run_spec.?.entrypoint[2], "'--filter' '@mimiskelda/heimdall^...'") != null);
}
