const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "GoImportInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return sr.go_pkg.thirdPartyTarget(ctx, input);
}

const testing = sr.testing;

test "provides its import path and needs one" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try t.withAttrs(.{ .name = "rsc.io_quote_v3" }, &.{.{ "importpath", testing.str("rsc.io/quote/v3") }}));
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    try std.testing.expectEqualDeep(try sr.go_pkg.importProvider(&t.ctx, "rsc.io/quote/v3"), out.providers[1]);
    try t.expectFailure(@This(), try t.withAttrs(.{ .name = "x" }, &.{.{ "importpath", testing.str("") }}), "attribute 'importpath' must not be empty");
}
