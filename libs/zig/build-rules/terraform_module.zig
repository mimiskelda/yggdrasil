const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "TerraformModuleInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    var out = try sr.target.sourceGroup(ctx, input);
    out.providers = try ctx.concat(sr.Provider, &.{ out.providers, &.{try sr.terraform.moduleProvider(ctx, input)} });
    return out;
}

const testing = sr.testing;

test "a terraform_module is a source group that names its directory" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), .{
        .pkg = "infra/live",
        .name = "live",
        .src_artifact_ids = &.{ 3, 5 },
        .deps = &.{.{ .label = "//infra/modules/network:network", .providers = &.{.{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 7 } }} }} }},
    });
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    try std.testing.expect(out.run_spec == null);
    try std.testing.expectEqualDeep(@as([]const sr.DepsetDecl, &.{.{ .direct = &.{ 3, 5 }, .transitive = &.{7} }}), out.depsets);
    try std.testing.expectEqualDeep(@as([]const sr.Provider, &.{
        .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 0 } }} },
        .{ .name = "TerraformModuleInfo", .fields = &.{.{ .key = "dir", .value = .{ .string = "infra/live" } }} },
    }), out.providers);
}
