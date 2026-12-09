const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{"DefaultInfo"};

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return sr.bun.scriptOrEntryTarget(ctx, input);
}

const testing = sr.testing;

const regent: sr.Input = .{ .pkg = "apps/regent" };

fn scriptOf(t: *testing.Fixture, input: sr.Input) ![]const u8 {
    const entrypoint = (try t.run(@This(), input)).run_spec.?.entrypoint;
    try std.testing.expectEqual(@as(usize, 4), entrypoint.len);
    try std.testing.expectEqualStrings("/bin/sh", entrypoint[0]);
    try std.testing.expectEqualStrings("-c", entrypoint[1]);
    try std.testing.expectEqualStrings("--", entrypoint[3]);
    return entrypoint[2];
}

test "runs the package's script, else its entry point, else bun, after installing the workspace" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try std.testing.expectEqualStrings(
        "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\ncd 'apps/regent' && exec 'bun' 'run' 'build' \"$@\"",
        try scriptOf(&t, try t.withAttrs(regent, &.{ .{ "script", testing.str("build") }, .{ "entry_point", testing.str("cli.ts") } })),
    );
    var root_pkg = try t.withAttrs(regent, &.{.{ "script", try t.strs(&.{"build"}) }});
    root_pkg.pkg = "";
    try std.testing.expectEqualStrings(
        "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'run' 'build' \"$@\"",
        try scriptOf(&t, root_pkg),
    );
    try std.testing.expectEqualStrings(
        "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'apps/regent/cli.ts' \"$@\"",
        try scriptOf(&t, try t.withAttrs(regent, &.{.{ "entry_point", testing.str("cli.ts") }})),
    );
    try std.testing.expectEqualStrings(
        "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' \"$@\"",
        try scriptOf(&t, regent),
    );
}

test "a package_name builds the package's dependencies first" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try std.testing.expectEqualStrings(
        "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\n'bun' 'run' '--filter' '@mimiskelda/regent-cli^...' '--if-present' 'build' >&2\nexec 'bun' 'apps/regent/cli.ts' \"$@\"",
        try scriptOf(&t, try t.withAttrs(regent, &.{ .{ "entry_point", testing.str("cli.ts") }, .{ "package_name", testing.str("@mimiskelda/regent-cli") } })),
    );
    try std.testing.expectEqualStrings(
        "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\n'bun' 'run' '--filter' '@mimiskelda/regent-cli^...' '--if-present' 'build' >&2\ncd 'apps/regent' && exec 'bun' 'run' 'build' \"$@\"",
        try scriptOf(&t, try t.withAttrs(regent, &.{ .{ "script", testing.str("build") }, .{ "package_name", testing.str("@mimiskelda/regent-cli") } })),
    );
}

test "pass_through_env must be strings and package_name a string" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try t.withAttrs(regent, &.{.{ "pass_through_env", testing.num("1") }}), "attribute 'pass_through_env' must be a string or a list of strings");
    try t.expectFailure(@This(), try t.withAttrs(regent, &.{.{ "package_name", try t.strs(&.{"a"}) }}), "attribute 'package_name' must be a string");
}

test "pass_through_env and toolchains extend Bun's" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const env = (try t.run(@This(), try t.withAttrs(regent, &.{.{ "pass_through_env", try t.strs(&.{ "GITHUB_*", "GH_TOKEN" }) }}))).run_spec.?.pass_through_env;
    try std.testing.expectEqualDeep(@as([]const []const u8, &(sr.bun.pass_through_env ++ .{ "GITHUB_*", "GH_TOKEN" })), env);
    const pulumi = (try t.run(@This(), try t.withAttrs(regent, &.{.{ "toolchains", testing.str("pulumi") }}))).run_spec.?.toolchains;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "bun", "pulumi", "rule_scripts" }), pulumi);
    const plain = (try t.run(@This(), regent)).run_spec.?.toolchains;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "bun", "rule_scripts" }), plain);
}
