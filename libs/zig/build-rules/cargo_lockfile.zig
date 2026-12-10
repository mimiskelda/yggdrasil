const std = @import("std");
const sr = @import("sindri_rule");
const rust = sr.rust;
const Cmd = sr.cmd.Cmd;
const Step = sr.action.Step;

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return sr.target.asCheck(ctx, try rust.cachedTarget(ctx, input, .{ .target = .host, .runtime = null, .deps = null, .steps = try steps(ctx) }));
}

fn metadata(ctx: *sr.Context) sr.Error!Cmd {
    return (try rust.cargo(ctx, "metadata")).args(ctx, &.{ .{ .lit = "--locked" }, sr.cmd.Arg.optOf("--format-version", .{ .lit = "1" }) });
}

fn steps(ctx: *sr.Context) sr.Error![]const Step {
    return ctx.list(Step, &.{
        rust.all_members_present,
        .{ .run_to = .{ .cmd = try metadata(ctx), .dest = .{ .lit = "/dev/null" } } },
        .{ .run = try Cmd.init("echo").arg(ctx, "Cargo.lock matches the workspace manifests") },
    });
}

test "checks the members and that Cargo.lock matches the manifests" {
    var t = sr.testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try t.run(@This(), .{ .name = "cargo-lock", .src_artifact_ids = &.{ 4, 5 }, .deps = try ctx.list(sr.Dep, &.{try rust.workspaceDep(ctx, "//:cargo-workspace", 2)}) });
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const action = out.actions[0];
    try std.testing.expectEqualDeep(try sr.action.render(ctx, try ctx.concat(Step, &.{ try rust.prelude(ctx, .host, null), try steps(ctx) }), .sandbox), action.argv);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", "set -eu\n'cargo_offline' 'metadata' '--locked' '--format-version' '1' >'/dev/null'", "--" }), try sr.action.render(ctx, &.{.{ .run_to = .{ .cmd = try metadata(ctx), .dest = .{ .lit = "/dev/null" } } }}, .sandbox));
    try std.testing.expectEqual(@as(usize, 0), action.outputs.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "rust", "zig" }), action.toolchains);
    try std.testing.expectEqualDeep(@as([]const sr.StoreRequest, &.{.{ .role = "cargo_crates", .label = "//:cargo-workspace" }}), action.stores);
    try std.testing.expectEqualDeep(sr.DepsetDecl{ .direct = &.{ 4, 5 }, .transitive = &.{2} }, out.depsets[0]);
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);
}
