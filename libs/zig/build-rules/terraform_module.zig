const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "TerraformModuleInfo", "StoreInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return sr.terraform.moduleTarget(ctx, input);
}

const testing = sr.testing;

test "a terraform_module is a source group that names its directory and defines no store without its own lock file" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), .{
        .label = "//infra/live:live",
        .pkg = "infra/live",
        .name = "live",
        .srcs = &.{ "a.tf", "b.tf" },
        .src_artifact_ids = &.{ 3, 5 },
        .deps = &.{.{ .label = "//infra/modules/network:network", .providers = &.{.{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 7 } }} }} }},
    });
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    try std.testing.expect(out.run_spec == null);
    try std.testing.expect(out.store == null);
    try std.testing.expectEqualDeep(@as([]const sr.DepsetDecl, &.{.{ .direct = &.{ 3, 5 }, .transitive = &.{7} }}), out.depsets);
    try std.testing.expectEqualDeep(@as([]const sr.Provider, &.{
        .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 0 } }} },
        .{ .name = "TerraformModuleInfo", .fields = &.{ .{ .key = "dir", .value = .{ .string = "infra/live" } }, .{ .key = "store", .value = .{ .string = "" } } } },
        .{ .name = "StoreInfo", .fields = &.{ .{ .key = "label", .value = .{ .string = "//infra/live:live" } }, .{ .key = "plugin", .value = .{ .string = "terraform" } } } },
    }), out.providers);
}

test "the module's own .terraform.lock.hcl defines the terraform plugin's store, named by the module" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), .{ .label = "//:root", .pkg = "", .name = "root", .srcs = &.{ ".terraform.lock.hcl", "main.tf" }, .src_artifact_ids = &.{ 1, 2 } });
    try std.testing.expectEqualStrings(
        \\{"depsets":[{"direct":[1,2],"generated":[],"transitive":[]}],"actions":[],"run_spec":null,"providers":[{"name":"DefaultInfo","fields":[{"key":"files","value":{"type":"depset","value":0}}]},{"name":"TerraformModuleInfo","fields":[{"key":"dir","value":{"type":"string","value":"."}},{"key":"store","value":{"type":"string","value":"//:root"}}]},{"name":"StoreInfo","fields":[{"key":"label","value":{"type":"string","value":"//:root"}},{"key":"plugin","value":{"type":"string","value":"terraform"}}]}],"externals":[],"store":{"plugin":"terraform","lockfiles":[".terraform.lock.hcl"]}}
    , try t.encode(out));
}
