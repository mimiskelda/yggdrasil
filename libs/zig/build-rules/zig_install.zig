const std = @import("std");
const sr = @import("sindri_rule");
const attr = sr.attr;
const zig = sr.zig;

pub const declared_providers = .{ "DefaultInfo", "ZigPrefixInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const step = try attr.requiredString(ctx, input, "step");
    const option = try attr.requiredString(ctx, input, "option");
    const outs = try attr.stringList(ctx, input, "outs");
    const args = try attr.optionalStringList(ctx, input, "flags");
    if (outs.len == 0) return ctx.fail("attribute 'outs' must name at least one file", .{});
    const out = try zig.target(ctx, input, .{ .step = step, .archive = "", .install = .{ .install = .{ .option = option, .outs = outs, .args = args } } });
    return sr.target.onTargetIf(ctx, out, zig.nativeFlags(args));
}

const testing = sr.testing;
const Attrs = []const struct { []const u8, sr.Value };

fn curlAttrs(t: *testing.Fixture, flags: []const []const u8) !Attrs {
    return t.ctx.arena.dupe(struct { []const u8, sr.Value }, &.{
        .{ "step", testing.str("c-libs") },
        .{ "option", testing.str("curl-prebuilt") },
        .{ "outs", try t.strs(&.{"lib/libcurl.a"}) },
        .{ "flags", try t.strs(flags) },
    });
}

fn curlInput(t: *testing.Fixture) !sr.Input {
    return t.withAttrs(.{ .pkg = "libs/zig/curl", .name = "c-libs" }, try curlAttrs(t, &.{"-Dcpu=baseline"}));
}

test "zig_install installs into a prefix its dependents get as an option" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const install_cmd = (try sr.cmd.Cmd.init("zig").args(ctx, &.{ .{ .lit = "build" }, .{ .lit = "c-libs" }, .{ .lit = "--summary" }, .{ .lit = "all" }, .{ .lit = "--prefix" }, .{ .lit = "c-libs" }, .{ .lit = "-Dcpu=baseline" } })).inDir("libs/zig/curl");
    const out = try t.run(@This(), try curlInput(&t));
    try std.testing.expect(out.run_spec == null);
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const steps = try ctx.concat(sr.action.Step, &.{ try zig.prelude(ctx, &.{}), &.{ .{ .run = try zig.fetch(ctx, "libs/zig/curl") }, .{ .run = install_cmd } } });
    try std.testing.expectEqualDeep(try sr.action.render(ctx, steps, .sandbox), out.actions[0].argv);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"libs/zig/curl/c-libs/lib/libcurl.a"}), out.actions[0].outputs);
    try std.testing.expectEqualDeep(try zig.prefixInfo(ctx, "curl-prebuilt", "libs/zig/curl/c-libs"), out.providers[1]);

    const hermetic_false = try t.withAttrs(try curlInput(&t), try ctx.concat(struct { []const u8, sr.Value }, &.{ try curlAttrs(&t, &.{"-Dcpu=baseline"}), &.{.{ "hermetic", .{ .bool = false } }} }));
    const kept = try t.run(@This(), hermetic_false);
    try std.testing.expectEqual(@as(usize, 1), kept.actions.len);
    try std.testing.expect(kept.run_spec == null);

    const app: sr.Input = .{ .pkg = "apps/app", .name = "test", .deps = try ctx.list(sr.Dep, &.{.{ .label = "//libs/zig/curl:c-libs", .providers = out.providers }}) };
    const dependent = try zig.target(ctx, app, .{ .step = "test", .archive = "", .install = .no_install });
    const app_build = try zig.build(ctx, "apps/app", "test");
    const app_steps = try ctx.concat(sr.action.Step, &.{ try zig.prelude(ctx, &.{}), &.{ .{ .run = try zig.fetch(ctx, "apps/app") }, .{ .run = try app_build.args(ctx, &.{.{ .lit = "-Dcurl-prebuilt=../../libs/zig/curl/c-libs" }}) } } });
    try std.testing.expectEqualDeep(try sr.action.render(ctx, app_steps, .sandbox), dependent.actions[0].argv);
    try std.testing.expectEqualDeep(try sr.action.render(ctx, &.{ .stop_unless_args, .{ .run = try app_build.rest(ctx) } }, .workspace), dependent.run_spec.?.entrypoint);
}

test "zig_install needs step, option and at least one out" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const cases = [_]struct { Attrs, []const u8 }{
        .{ &.{ .{ "option", testing.str("o") }, .{ "outs", try t.strs(&.{"a"}) } }, "missing required string attribute 'step'" },
        .{ &.{ .{ "step", testing.str("s") }, .{ "outs", try t.strs(&.{"a"}) } }, "missing required string attribute 'option'" },
        .{ &.{ .{ "step", testing.str("s") }, .{ "option", testing.str("o") } }, "missing required attribute 'outs'" },
        .{ &.{ .{ "step", testing.str("s") }, .{ "option", testing.str("o") }, .{ "outs", try t.strs(&.{}) } }, "attribute 'outs' must name at least one file" },
    };
    for (cases) |c| try t.expectFailure(@This(), try t.withAttrs(.{ .pkg = "p", .name = "n" }, c[0]), c[1]);
}

test "zig_install runs on the target unless a flag names another OS" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const cases = [_]struct { []const []const u8, sr.Exec }{
        .{ &.{"-Dcpu=baseline"}, .target },
        .{ &.{ "-Dcpu=baseline", "-Dtarget=aarch64-macos.15.0" }, .target },
        .{ &.{"-Dtarget=x86_64-linux-musl"}, .any },
    };
    for (cases) |c| {
        const out = try t.run(@This(), try t.withAttrs(.{ .pkg = "libs/zig/curl", .name = "c-libs" }, try curlAttrs(&t, c[0])));
        try std.testing.expectEqual(@as(usize, 1), out.actions.len);
        try std.testing.expectEqual(c[1], out.actions[0].exec);
    }
}
