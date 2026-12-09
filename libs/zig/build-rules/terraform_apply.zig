const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "PublishInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return sr.terraform.changeTarget(ctx, input, .apply);
}

const testing = sr.testing;

const module_input: sr.Input = .{ .pkg = "infra/live", .name = "apply", .deps = &.{.{ .label = "//infra/live:live", .providers = &.{
    .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 4 } }} },
    .{ .name = "TerraformModuleInfo", .fields = &.{.{ .key = "dir", .value = .{ .string = "infra/live" } }} },
} }} };

fn scriptOf(out: sr.Output) []const u8 {
    const spec = out.run_spec orelse return "";
    if (spec.entrypoint.len != 4 or !std.mem.eql(u8, spec.entrypoint[0], "/bin/sh")) return "";
    return spec.entrypoint[2];
}

fn expected(t: *testing.Fixture, binary: []const u8) ![]const u8 {
    return t.ctx.print(
        \\set -eu
        \\cd "$SINDRI_WORKSPACE_ROOT"
        \\'{0s}' '-chdir=infra/live' 'init' >&2
        \\if [ "${{SINDRI_DRY_RUN:-}}" = 1 ]; then
        \\  printf '%s\n' 'sindri run --dry-run: planning only' >&2
        \\  for sindri_a in "$@"; do
        \\    shift
        \\    case "$sindri_a" in -auto-approve | -auto-approve=* | --auto-approve | --auto-approve=*) ;; *) set -- "$@" "$sindri_a" ;; esac
        \\  done
        \\  exec '{0s}' '-chdir=infra/live' 'plan' "$@"
        \\fi
        \\exec '{0s}' '-chdir=infra/live' 'apply' "$@"
    , .{binary});
}

test "apply plans on a dry run and otherwise runs apply, a publish target" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), module_input);
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"*"}), out.run_spec.?.pass_through_env);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"opentofu"}), out.run_spec.?.toolchains);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"terraform:infra/live"}), out.run_spec.?.locks);
    try std.testing.expectEqual(@as(usize, 2), out.providers.len);
    try std.testing.expectEqualStrings("PublishInfo", out.providers[1].name);
    try std.testing.expectEqualStrings(try expected(&t, "tofu"), scriptOf(out));
    const tf = try t.run(@This(), try t.withAttrs(module_input, &.{ .{ "toolchain", testing.str("terraform") }, .{ "binary", testing.str("terraform") } }));
    try std.testing.expectEqualStrings(try expected(&t, "terraform"), scriptOf(tf));
    try t.expectFailure(@This(), .{ .name = "apply" }, "deps must include a terraform_module target (it provides TerraformModuleInfo)");
}
