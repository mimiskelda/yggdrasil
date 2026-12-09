const std = @import("std");
const sr = @import("sindri_rule");
const target = sr.target;
const bun = sr.bun;
const npm = sr.npm;

pub const declared_providers = .{ "DefaultInfo", "NpmPackageInfo", "PublishInfo" };

pub const script_lines = sr.action.scriptLines(
    \\set -eu
    \\TARBALL="$PWD/$1"
    \\PKG_NAME="$2"
    \\POLICY="$PWD/$3"
    \\shift 3
    \\if [ "${SINDRI_DRY_RUN:-}" = 1 ]; then set -- "$@" --dry-run; fi
    \\STAGE="$(mktemp -d)"
    \\trap 'rm -rf "$STAGE"' EXIT
    \\cp "$TARBALL" "$STAGE/"
    \\(cd "$STAGE" && exec bun "$SINDRI_TOOLCHAIN_RULE_SCRIPTS/npm-publish.ts" --policy "$POLICY" --name "$PKG_NAME" "$@")
);

const extra_env = [_][]const u8{ "GITHUB_REPOSITORY", "GH_TOKEN", "GITHUB_TOKEN", "NODE_AUTH_TOKEN", "NPM_PUBLISH_LOCK_DIR" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const info = try npm.fromDeps(ctx, input);
    const inputs = try target.inputsDepset(ctx, input);
    var out = try target.runTarget(ctx, input, .{
        .entrypoint = try ctx.list([]const u8, &.{ "/bin/sh", "-c", try std.mem.join(ctx.arena, "\n", script_lines), "--", info.tarball, info.package_name, info.policy }),
        .pass_through_env = &(bun.pass_through_env ++ extra_env),
        .toolchains = &(bun.toolchains ++ .{"rule_scripts"}),
    });
    out.depsets = try ctx.list(sr.DepsetDecl, &.{.{
        .direct = inputs.direct,
        .generated = inputs.generated,
        .transitive = try ctx.concat(u64, &.{ inputs.transitive, &.{info.publish_files} }),
    }});
    var unpublished = info;
    unpublished.publish_files = 0;
    return npm.addProvider(ctx, try target.withMarker(ctx, out, "PublishInfo"), unpublished);
}

const testing = sr.testing;

const archive = "dist/apps/regent/mimiskelda-regent-cli.tgz";

const regent: sr.Input = .{
    .pkg = "apps/regent",
    .deps = &.{.{ .label = "//apps/regent:package", .providers = &.{
        .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 4 } }} },
        .{ .name = "NpmPackageInfo", .fields = &.{
            .{ .key = "tarball", .value = .{ .string = archive } },
            .{ .key = "package_name", .value = .{ .string = "@mimiskelda/regent-cli" } },
            .{ .key = "policy", .value = .{ .string = "policy/npm.ts" } },
            .{ .key = "publish_files", .value = .{ .depset = 5 } },
        } },
    } }},
};

test "publishes the packaged tarball with its name and policy, from the package's publish files" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), regent);
    try std.testing.expectEqualDeep(@as([]const sr.DepsetDecl, &.{.{ .transitive = &.{ 4, 5 } }}), out.depsets);
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    try std.testing.expectEqualDeep(@as([]const sr.Provider, &.{
        .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 0 } }} },
        .{ .name = "PublishInfo" },
        .{ .name = "NpmPackageInfo", .fields = &.{
            .{ .key = "tarball", .value = .{ .string = archive } },
            .{ .key = "package_name", .value = .{ .string = "@mimiskelda/regent-cli" } },
            .{ .key = "policy", .value = .{ .string = "policy/npm.ts" } },
            .{ .key = "publish_files", .value = .{ .depset = 0 } },
        } },
    }), out.providers);
    const spec = out.run_spec.?;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "--", archive, "@mimiskelda/regent-cli", "policy/npm.ts" }), spec.entrypoint[3..]);
    try std.testing.expect(sr.contains(spec.pass_through_env, "NODE_AUTH_TOKEN"));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "bun", "rule_scripts" }), spec.toolchains);
}

test "the publish script neither installs, builds, packs nor releases" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), regent);
    const s = out.run_spec.?.entrypoint[2];
    for ([_][]const u8{ "bun install", "build", "pm pack", "release-please" }) |word| {
        try std.testing.expect(std.mem.indexOf(u8, s, word) == null);
    }
}

test "needs an npm_package dep" {
    var t = testing.Fixture.init();
    defer t.deinit();
    var no_deps = regent;
    no_deps.deps = &.{};
    try t.expectFailure(@This(), no_deps, "deps must include an npm_package target (it provides NpmPackageInfo)");
}
