const std = @import("std");
const sr = @import("sindri_rule");
const rust = sr.rust;
const Cmd = sr.cmd.Cmd;
const Arg = sr.cmd.Arg;

pub const declared_providers = .{ "DefaultInfo", "FixInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try sr.attr.checkMoved(ctx, input, "rust_fmt_check");
    const cmd = try fmtCmd(ctx, input);
    return sr.target.asFix(ctx, try sr.toolchain.runTarget(ctx, input, "rust", &.{.{ .run = cmd }}));
}

fn fmtCmd(ctx: *sr.Context, input: sr.Input) sr.Error!Cmd {
    const srcs = try rust.rustfmtSrcs(ctx, input);
    const ins = try ctx.arena.alloc(Arg, srcs.len);
    for (srcs, ins) |p, *a| a.* = .{ .in = p };
    return (try (try rust.rustfmtCmd(ctx)).args(ctx, ins)).rest(ctx);
}

const testing = sr.testing;

const fmt_input: sr.Input = .{ .pkg = "libs/rust/greet", .name = "fmt", .srcs = &.{ "src/lib.rs", "src/a.rs" }, .src_artifact_ids = &.{ 1, 2 } };

test "formats the srcs with the workspace rustfmt.toml" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "rustfmt", "--config-path", "rustfmt.toml", "libs/rust/greet/src/lib.rs", "libs/rust/greet/src/a.rs", "$@" }), try (try fmtCmd(ctx, fmt_input)).render(ctx));
    const out = try t.run(@This(), fmt_input);
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    const spec = out.run_spec.?;
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"rust"}), spec.toolchains);
    try std.testing.expectEqualStrings("FixInfo", out.providers[1].name);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", "set -eu\ncd \"$SINDRI_WORKSPACE_ROOT\"\nexec 'rustfmt' '--config-path' 'rustfmt.toml' 'libs/rust/greet/src/lib.rs' 'libs/rust/greet/src/a.rs' \"$@\"", "--" }), spec.entrypoint);
}

test "names the srcs or attribute it rejects" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), .{ .name = "fmt" }, "attribute 'srcs' must name at least one file");
    var mixed = fmt_input;
    mixed.srcs = &.{ "Cargo.toml", "src/lib.rs" };
    try t.expectFailure(@This(), mixed, "attribute 'srcs' must name only .rs files, got 'libs/rust/greet/Cargo.toml'");
    try t.expectFailure(@This(), try t.withAttrs(fmt_input, &.{.{ "check", .{ .bool = true } }}), "attribute 'check' is gone: use the `rust_fmt_check` rule for the check");
}
