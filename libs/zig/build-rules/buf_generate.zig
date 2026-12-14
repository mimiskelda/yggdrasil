const std = @import("std");
const sr = @import("sindri_rule");
const attr = sr.attr;
const buf = sr.buf;

pub const declared_providers = .{ "DefaultInfo", "FixInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try attr.checkMoved(ctx, input, "buf_generate_check");
    const generator = try buf.generator(ctx, input);
    const toolchains = try ctx.concat([]const u8, &.{ &buf.toolchains, try buf.generatorToolchains(ctx, generator) });
    const binaries = try buf.pluginBinaries(ctx, input);
    const copy: []const sr.action.Step = if (binaries.len == 0) &.{} else &.{.{ .copy_to_workspace = binaries }};
    const steps = try ctx.concat(sr.action.Step, &.{ copy, &.{.{ .run = try generator.rest(ctx) }} });
    return sr.target.asFix(ctx, try sr.bun.runTargetWithToolchains(ctx, input, .{ .steps = steps }, toolchains));
}

const testing = sr.testing;

const layout = [_]struct { []const u8, std.json.Value }{
    .{ "scope", testing.str("acme") },
    .{ "header", testing.str("Made by //schema:generate. DO NOT EDIT.") },
    .{ "gen_root", testing.str("out/gen") },
};

fn expectEntrypoint(t: *testing.Fixture, attrs: []const struct { []const u8, std.json.Value }, script: []const u8) !void {
    const commands = try sr.bun.commandsOf(&t.ctx, try t.run(@This(), try t.withAttrs(.{}, attrs)));
    try std.testing.expectEqual(@as(?[]const []const u8, null), commands.action);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", script, "--" }), commands.entrypoint);
}

test "runs the generator in the workspace after an install" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try expectEntrypoint(&t, &layout, "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/buf-generate.ts' '--scope' 'acme' '--header=Made by //schema:generate. DO NOT EDIT.' '--gen-root=out/gen' \"$@\"");
    try expectEntrypoint(&t, &.{.{ "generator", try t.strs(&.{"tools/gen.ts"}) }}, "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'tools/gen.ts' \"$@\"");
    try expectEntrypoint(&t, &.{ .{ "generator", testing.str("tools/gen.ts") }, .{ "gen_root", testing.str("gen") } }, "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'tools/gen.ts' '--gen-root=gen' \"$@\"");
}

test "copies the plugin binaries its deps built into the workspace before generating" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const attrs = layout ++ .{ .{ "trees", try t.strs(&.{"zig/proto=zig_library"}) }, .{ "plugin_binaries", try t.strs(&.{"tools/gen/bin/protoc-gen-zig"}) } };
    try expectEntrypoint(&t, &attrs, "set -eu\nSINDRI_OUTPUTS=\"$PWD\"\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\nmkdir -p \"$(dirname 'tools/gen/bin/protoc-gen-zig')\"\nrm -f 'tools/gen/bin/protoc-gen-zig'\ncp \"$SINDRI_OUTPUTS\"/'tools/gen/bin/protoc-gen-zig' 'tools/gen/bin/protoc-gen-zig'\nexec 'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/buf-generate.ts' '--scope' 'acme' '--header=Made by //schema:generate. DO NOT EDIT.' '--gen-root=out/gen' '--tree' 'zig/proto=zig_library' \"$@\"");
}

test "fails on a missing or malformed layout and on the retired check attribute" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), .{}, "missing required string attribute 'scope'");
    try t.expectFailure(@This(), try t.withAttrs(.{}, layout[0..2]), "missing required string attribute 'gen_root'");
    try t.expectFailure(@This(), try t.withAttrs(.{}, &.{ layout[0], layout[1], .{ "gen_root", testing.str("../gen") } }), "attribute 'gen_root' must be a workspace-relative directory such as \"gen\", without '.' or '..' segments: ../gen");
    try t.expectFailure(@This(), try t.withAttrs(.{}, &.{ layout[0], layout[1], .{ "gen_root", testing.str("/gen") } }), "attribute 'gen_root' must be a workspace-relative directory such as \"gen\", without '.' or '..' segments: /gen");
    try t.expectFailure(@This(), try t.withAttrs(.{}, &.{.{ "check", .{ .bool = true } }}), "attribute 'check' is gone: use the `buf_generate_check` rule for the check");
    try t.expectFailure(@This(), try t.withAttrs(.{}, &(layout ++ .{.{ "trees", try t.strs(&.{"go/*=filegroup"}) }})), "attribute 'trees' takes <lang>/<dir>=<rule> entries such as \"zig/proto=zig_library\" and <lang>/* entries such as \"go/*\": go/*=filegroup");
}

test "passes a pattern tree beside a declared one to the generator" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const attrs = layout ++ .{.{ "trees", try t.strs(&.{ "zig/proto=zig_library", "go/*" }) }};
    try expectEntrypoint(&t, &attrs, "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\n'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/workspace-lock.ts' 'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/buf-generate.ts' '--scope' 'acme' '--header=Made by //schema:generate. DO NOT EDIT.' '--gen-root=out/gen' '--tree' 'zig/proto=zig_library' '--tree' 'go/*' \"$@\"");
}

test "is an uncached fix with buf and the generator's toolchains" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const packaged = try t.run(@This(), try t.withAttrs(.{}, &layout));
    try std.testing.expectEqual(@as(usize, 0), packaged.actions.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "bun", "buf", "rule_scripts" }), packaged.run_spec.?.toolchains);
    try std.testing.expectEqualStrings("FixInfo", packaged.providers[1].name);
    const own = try t.run(@This(), try t.withAttrs(.{}, &.{.{ "generator", testing.str("g.ts") }}));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "bun", "buf", "rule_scripts" }), own.run_spec.?.toolchains);
}
