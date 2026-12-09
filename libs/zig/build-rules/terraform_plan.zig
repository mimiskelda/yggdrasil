const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{"DefaultInfo"};

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return sr.terraform.changeTarget(ctx, input, .plan);
}

const testing = sr.testing;

const module_input: sr.Input = .{ .pkg = "infra/live", .name = "plan", .deps = &.{.{ .label = "//infra/live:live", .providers = &.{
    .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 4 } }} },
    .{ .name = "TerraformModuleInfo", .fields = &.{.{ .key = "dir", .value = .{ .string = "infra/live" } }} },
} }} };

fn scriptOf(out: sr.Output) []const u8 {
    const spec = out.run_spec orelse return "";
    if (spec.entrypoint.len != 4 or !std.mem.eql(u8, spec.entrypoint[0], "/bin/sh")) return "";
    return spec.entrypoint[2];
}

test "plan runs init and plan in the module from the workspace" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), module_input);
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"*"}), out.run_spec.?.pass_through_env);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"opentofu"}), out.run_spec.?.toolchains);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"terraform:infra/live"}), out.run_spec.?.locks);
    try std.testing.expectEqual(@as(usize, 1), out.providers.len);
    try std.testing.expectEqualStrings("set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'tofu' '-chdir=infra/live' 'init' >&2\nexec 'tofu' '-chdir=infra/live' 'plan' \"$@\"", scriptOf(out));
    const tf = try t.run(@This(), try t.withAttrs(module_input, &.{ .{ "toolchain", testing.str("terraform") }, .{ "binary", testing.str("terraform") } }));
    try std.testing.expectEqualStrings("set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'terraform' '-chdir=infra/live' 'init' >&2\nexec 'terraform' '-chdir=infra/live' 'plan' \"$@\"", scriptOf(tf));
    try t.expectFailure(@This(), .{ .name = "plan" }, "deps must include a terraform_module target (it provides TerraformModuleInfo)");
}
