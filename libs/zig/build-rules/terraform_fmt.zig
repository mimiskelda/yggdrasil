const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "FixInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try sr.attr.checkMoved(ctx, input, "terraform_fmt_check");
    const dir = try sr.terraform.moduleDir(ctx, input);
    const t = sr.terraform.tool(input);
    return sr.target.asFix(ctx, try sr.toolchain.runTarget(ctx, input, t.toolchain, try sr.terraform.fmtSteps(ctx, t, dir)));
}

const testing = sr.testing;

const module_input: sr.Input = .{ .pkg = "infra/live", .name = "fmt", .deps = &.{.{ .label = "//infra/live:live", .providers = &.{
    .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 4 } }} },
    .{ .name = "TerraformModuleInfo", .fields = &.{.{ .key = "dir", .value = .{ .string = "infra/live" } }} },
} }} };

test "fmt formats the module and its tests directory in the workspace, a fix target" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), module_input);
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"opentofu"}), out.run_spec.?.toolchains);
    try std.testing.expectEqualStrings("FixInfo", out.providers[1].name);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'tofu' 'fmt' \"$@\" 'infra/live'\nif [ -d 'infra/live/tests' ]; then 'tofu' 'fmt' \"$@\" '-recursive' 'infra/live/tests'; fi", "--" }), out.run_spec.?.entrypoint);
    const tf = try t.run(@This(), try t.withAttrs(module_input, &.{ .{ "toolchain", testing.str("terraform") }, .{ "binary", testing.str("terraform") } }));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"terraform"}), tf.run_spec.?.toolchains);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'terraform' 'fmt' \"$@\" 'infra/live'\nif [ -d 'infra/live/tests' ]; then 'terraform' 'fmt' \"$@\" '-recursive' 'infra/live/tests'; fi", "--" }), tf.run_spec.?.entrypoint);
}

test "fmt rejects check and needs a module" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try t.withAttrs(module_input, &.{.{ "check", .{ .bool = true } }}), "attribute 'check' is gone: use the `terraform_fmt_check` rule for the check");
    try t.expectFailure(@This(), .{ .name = "fmt" }, "deps must include a terraform_module target (it provides TerraformModuleInfo)");
}
