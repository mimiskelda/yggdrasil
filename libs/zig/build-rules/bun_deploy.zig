const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "PublishInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const honours_dry_run = try sr.attr.boolOr(ctx, input, "dry_run", false);
    const first: []const sr.action.Step = if (honours_dry_run) &.{} else try ctx.list(sr.action.Step, &.{try refuseDryRun(ctx, input.label)});
    return sr.target.withMarker(ctx, try sr.bun.scriptOrEntryTargetWith(ctx, input, first), "PublishInfo");
}

fn refuseDryRun(ctx: *sr.Context, label: []const u8) sr.Error!sr.action.Step {
    return .{ .run = try (try (try sr.cmd.Cmd.init("/bin/sh").arg(ctx, "-c")).arg(ctx, "if [ \"${SINDRI_DRY_RUN:-}\" = 1 ]; then echo \"$0 does not support --dry-run: its script does not honour SINDRI_DRY_RUN (set dry_run #true on the target once it does)\" >&2; exit 2; fi")).arg(ctx, label) };
}

const testing = sr.testing;

const stack: sr.Input = .{ .label = "//stacks/services/draupnir:deploy", .pkg = "stacks/services/draupnir" };

test "deploys with the extra toolchains and the PublishInfo marker" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try t.withAttrs(stack, &.{ .{ "script", testing.str("deploy") }, .{ "toolchains", testing.str("pulumi") } }));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "bun", "pulumi", "rule_scripts" }), out.run_spec.?.toolchains);
    try std.testing.expectEqual(@as(usize, 2), out.providers.len);
    try std.testing.expectEqualStrings("PublishInfo", out.providers[1].name);
}

test "refuses a dry run unless the target honours it" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const refusing = try t.run(@This(), try t.withAttrs(stack, &.{ .{ "script", testing.str("deploy") }, .{ "package_name", testing.str("@mimiskelda/stack-services-draupnir") } }));
    const refusing_script = sr.action.scriptLines(
        \\set -eu
        \\cd "$SINDRI_WORKSPACE_ROOT"
        \\'bun' "$SINDRI_TOOLCHAIN_RULE_SCRIPTS"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2
        \\'/bin/sh' '-c' 'if [ "${SINDRI_DRY_RUN:-}" = 1 ]; then echo "$0 does not support --dry-run: its script does not honour SINDRI_DRY_RUN (set dry_run #true on the target once it does)" >&2; exit 2; fi' '//stacks/services/draupnir:deploy'
        \\'bun' 'run' '--filter' '@mimiskelda/stack-services-draupnir^...' '--if-present' 'build' >&2
        \\cd 'stacks/services/draupnir' && exec 'bun' 'run' 'deploy' "$@"
    );
    try std.testing.expectEqualStrings(try std.mem.join(t.ctx.arena, "\n", refusing_script), refusing.run_spec.?.entrypoint[2]);
    const honouring = try t.run(@This(), try t.withAttrs(stack, &.{ .{ "script", testing.str("deploy") }, .{ "dry_run", .{ .bool = true } } }));
    try std.testing.expectEqualStrings(
        "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\ncd 'stacks/services/draupnir' && exec 'bun' 'run' 'deploy' \"$@\"",
        honouring.run_spec.?.entrypoint[2],
    );
}

test "dry_run must be a boolean and pass_through_env strings" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try t.withAttrs(stack, &.{.{ "dry_run", testing.str("yes") }}), "attribute 'dry_run' must be a boolean");
    try t.expectFailure(@This(), try t.withAttrs(stack, &.{.{ "pass_through_env", testing.num("1") }}), "attribute 'pass_through_env' must be a string or a list of strings");
}
