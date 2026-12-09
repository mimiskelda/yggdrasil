const std = @import("std");
const sr = @import("sindri_rule");
const rust = sr.rust;
const Cmd = sr.cmd.Cmd;
const Arg = sr.cmd.Arg;
const Step = sr.action.Step;

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try sr.attr.alwaysChecks(ctx, input, "rust_fmt_check");
    const srcs = try rust.rustfmtSrcs(ctx, input);
    var a = try sr.action.Action.init(0).steps(ctx, try checkSteps(ctx, srcs));
    a = try a.toolchains(ctx, &.{"rust"});
    return sr.target.asCheck(ctx, try rust.cachedOutput(ctx, input, try a.build(ctx)));
}

fn checkSteps(ctx: *sr.Context, srcs: []const []const u8) sr.Error![]const Step {
    const files = try ctx.arena.alloc(Arg, srcs.len);
    for (srcs, files) |p, *f| f.* = .{ .in = p };
    return ctx.list(Step, &.{
        .{ .scratch = &.{"HOME"} },
        .{ .require_files = .{ .files = &.{"rustfmt.toml"}, .hint = "add //:cargo-workspace to this target's deps" } },
        .{ .run = try (try (try rust.rustfmtCmd(ctx)).flag(ctx, "--check")).args(ctx, files) },
        .{ .run = try (try Cmd.init("printf").arg(ctx, "%s is formatted\\n")).args(ctx, files) },
    });
}

const testing = sr.testing;

const fmt_input: sr.Input = .{ .pkg = "libs/rust/greet", .name = "fmt", .srcs = &.{ "src/lib.rs", "src/a.rs" }, .src_artifact_ids = &.{ 1, 2 } };

test "checks the formatting in a cached action" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const script =
        \\set -eu
        \\export TMPDIR=/tmp HOME="$PWD/.sindri-home"
        \\mkdir -p "$HOME"
        \\for sindri_f in 'rustfmt.toml'; do
        \\  [ -f "$sindri_f" ] || { printf 'missing input %s: %s\n' "$sindri_f" 'add //:cargo-workspace to this target'\''s deps' >&2; exit 1; }
        \\done
        \\'rustfmt' '--config-path' 'rustfmt.toml' '--check' 'libs/rust/greet/src/lib.rs' 'libs/rust/greet/src/a.rs'
        \\exec 'printf' '%s is formatted\n' 'libs/rust/greet/src/lib.rs' 'libs/rust/greet/src/a.rs'
    ;
    const out = try t.run(@This(), fmt_input);
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", script, "--" }), a.argv);
    try std.testing.expectEqual(@as(usize, 0), a.outputs.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"rust"}), a.toolchains);
    try std.testing.expectEqualDeep(@as([]const sr.EnvVar, &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }}), a.env);
    try std.testing.expectEqualDeep(@as([]const sr.DepsetDecl, &.{ .{ .direct = &.{ 1, 2 } }, .{} }), out.depsets);
    const spec = out.run_spec.?;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"", "--" }), spec.entrypoint);
    try std.testing.expectEqual(@as(u64, 1), spec.input_depset);
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);
}

test "names the srcs or attribute it rejects" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), .{ .name = "fmt" }, "attribute 'srcs' must name at least one file");
    var mixed = fmt_input;
    mixed.srcs = &.{ "src/lib.rs", "build.zig" };
    try t.expectFailure(@This(), mixed, "attribute 'srcs' must name only .rs files, got 'libs/rust/greet/build.zig'");
    try t.expectFailure(@This(), try t.withAttrs(fmt_input, &.{.{ "check", .{ .bool = false } }}), "`rust_fmt_check` always checks; remove `check`");
}
