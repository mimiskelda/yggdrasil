const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try sr.attr.alwaysChecks(ctx, input, "terraform_fmt_check");
    const dir = try sr.terraform.moduleDir(ctx, input);
    const t = sr.terraform.tool(input);
    return sr.terraform.cachedCheck(ctx, input, t, try sr.terraform.fmtCheckSteps(ctx, t, dir), &.{});
}

const testing = sr.testing;

const module_input: sr.Input = .{ .pkg = "infra/live", .name = "fmt-check", .deps = &.{.{ .label = "//infra/live:live", .providers = &.{
    .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 4 } }} },
    .{ .name = "TerraformModuleInfo", .fields = &.{.{ .key = "dir", .value = .{ .string = "infra/live" } }} },
} }} };

test "fmt-check is a cached check of the module's formatting and its tests directory's" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), module_input);
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{
        "/bin/sh",
        "-c",
        "set -eu\nexport TMPDIR=/tmp HOME=\"$PWD/.sindri-home\"\nmkdir -p \"$HOME\"\n'tofu' 'fmt' '-check' '-diff' 'infra/live'\nif [ -d 'infra/live/tests' ]; then 'tofu' 'fmt' '-check' '-diff' '-recursive' 'infra/live/tests'; fi\n'printf' '%s is formatted\\n' 'infra/live'",
        "--",
    }), a.argv);
    try std.testing.expectEqual(@as(usize, 0), a.outputs.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"opentofu"}), a.toolchains);
    try std.testing.expectEqualDeep(@as([]const sr.EnvVar, &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }}), a.env);
    try std.testing.expectEqualDeep(@as([]const sr.DepsetDecl, &.{ .{ .transitive = &.{4} }, .{} }), out.depsets);
    try std.testing.expectEqual(@as(u64, 1), out.run_spec.?.input_depset);
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);
    const tf = try t.run(@This(), try t.withAttrs(module_input, &.{ .{ "toolchain", testing.str("terraform") }, .{ "binary", testing.str("terraform") } }));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"terraform"}), tf.actions[0].toolchains);
    try std.testing.expect(std.mem.indexOf(u8, tf.actions[0].argv[2], "'terraform' 'fmt' '-check' '-diff' 'infra/live'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, tf.actions[0].argv[2], "if [ -d 'infra/live/tests' ]; then 'terraform' 'fmt' '-check' '-diff' '-recursive' 'infra/live/tests'; fi") != null);
    var at_root = module_input;
    at_root.pkg = "";
    at_root.deps = &.{.{ .label = "//:root", .providers = &.{
        .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 4 } }} },
        .{ .name = "TerraformModuleInfo", .fields = &.{.{ .key = "dir", .value = .{ .string = "." } }} },
    } }};
    const root = try t.run(@This(), at_root);
    try std.testing.expect(std.mem.indexOf(u8, root.actions[0].argv[2], "if [ -d 'tests' ]; then 'tofu' 'fmt' '-check' '-diff' '-recursive' 'tests'; fi") != null);
}

test "fmt-check always checks and needs a module" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try t.withAttrs(module_input, &.{.{ "check", .{ .bool = false } }}), "`terraform_fmt_check` always checks; remove `check`");
    try t.expectFailure(@This(), .{ .name = "fmt-check" }, "deps must include a terraform_module target (it provides TerraformModuleInfo)");
}
