const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{ "DefaultInfo", "PublishInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return sr.terraform.vendorTarget(ctx, input);
}

const testing = sr.testing;

fn moduleInput(comptime pkg: []const u8, comptime dir: []const u8) sr.Input {
    return .{ .pkg = pkg, .name = "modules-vendor", .deps = &.{.{ .label = "//" ++ pkg ++ ":mod", .providers = &.{
        .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 4 } }} },
        .{ .name = "TerraformModuleInfo", .fields = &.{.{ .key = "dir", .value = .{ .string = dir } }} },
    } }} };
}

const module_input = moduleInput("infra/live", "infra/live");

fn scriptOf(out: sr.Output) []const u8 {
    const spec = out.run_spec orelse return "";
    if (spec.entrypoint.len != 4 or !std.mem.eql(u8, spec.entrypoint[0], "/bin/sh")) return "";
    return spec.entrypoint[2];
}

fn expected(t: *testing.Fixture, binary: []const u8, chdir: []const u8, path: []const u8, rewrite: []const u8, marker: []const u8) ![]const u8 {
    return t.ctx.print(
        \\set -eu
        \\cd "$SINDRI_WORKSPACE_ROOT"
        \\sindri_tmp="$(mktemp -d "${{TMPDIR:-/tmp}}/sindri.XXXXXX")"
        \\trap 'rm -rf "$sindri_tmp"' EXIT
        \\sindri_tmp="$(cd "$sindri_tmp" && pwd -P)"
        \\export TF_DATA_DIR="$sindri_tmp/sindri-tf-data"
        \\'{0s}' '-chdir={1s}' 'get' "$@" >&2
        \\sindri_m="$TF_DATA_DIR/modules"
        \\find "$sindri_m" -name '.*' -prune -exec rm -rf {{}} +
        \\sindri_links="$(cd "$sindri_m" && find . -type l)"
        \\if [ -n "$sindri_links" ]; then
        \\  printf '%s: left unchanged: the downloaded modules hold symbolic links, and a vendored link would make Sindri read files outside the tree:\n%s\n' '{2s}' "$sindri_links" >&2
        \\  exit 1
        \\fi
        \\sindri_json="$(sed '{3s}' "$sindri_m/modules.json")"
        \\printf '%s\n' "$sindri_json" >"$sindri_m/modules.json"
        \\sindri_n="$(tr '{{' '\n' <"$sindri_m/modules.json" | grep -c '{4s}' || :)"
        \\if [ "${{SINDRI_DRY_RUN:-}}" = 1 ]; then
        \\  printf '%s: sindri run --dry-run: would vendor %s module(s); left unchanged\n' '{2s}' "$sindri_n" >&2
        \\  exit 0
        \\fi
        \\sindri_parent="$(dirname '{2s}')"
        \\mkdir -p "$sindri_parent"
        \\sindri_stage="$(mktemp -d "$sindri_parent/.sindri-vendor.XXXXXX")"
        \\trap 'rm -rf "$sindri_tmp" "$sindri_stage"' EXIT
        \\mv "$sindri_m" "$sindri_stage/modules"
        \\rm -rf '{2s}'
        \\mv "$sindri_stage/modules" '{2s}'
        \\printf '%s: vendored %s module(s); commit it\n' '{2s}' "$sindri_n"
    , .{ binary, chdir, path, rewrite, marker });
}

test "modules-vendor downloads the remote modules and vendors them, a publish target" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), module_input);
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"*"}), out.run_spec.?.pass_through_env);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"opentofu"}), out.run_spec.?.toolchains);
    try std.testing.expectEqualStrings("PublishInfo", out.providers[1].name);
    try std.testing.expectEqualStrings(
        try expected(&t, "tofu", "infra/live", "infra/live/terraform_modules", "s/\"Dir\":\"\\/[^\"]*\\/sindri-tf-data\\/modules\\//\"Dir\":\"terraform_modules\\//g", "\"Dir\":\"terraform_modules/"),
        scriptOf(out),
    );
    const at_root = try t.run(@This(), try t.withAttrs(moduleInput("", "."), &.{ .{ "dir", testing.str("vendor/tf") }, .{ "toolchain", testing.str("terraform") }, .{ "binary", testing.str("terraform") } }));
    try std.testing.expectEqualStrings(
        try expected(&t, "terraform", ".", "vendor/tf", "s/\"Dir\":\"\\/[^\"]*\\/sindri-tf-data\\/modules\\//\"Dir\":\"vendor\\/tf\\//g", "\"Dir\":\"vendor/tf/"),
        scriptOf(at_root),
    );
    const toolchain = try t.run(@This(), try t.withAttrs(module_input, &.{.{ "toolchain", testing.str("terraform") }}));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"terraform"}), toolchain.run_spec.?.toolchains);
}

test "modules-vendor rejects a dir outside the module and needs a module" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const message = "attribute 'dir' must be a relative path inside the module directory: letters, digits, '.', '_', '-' and '/', with no empty components, none starting with '.' and none named node_modules or sindri-out, which Sindri skips";
    for ([_][]const u8{ "", "/abs", "..", "a/../b", "a//b", ".", "a/./b", "a/", "it's", ".vendor", "a/.b", "node_modules", "a/sindri-out/b" }) |value| {
        try t.expectFailure(@This(), try t.withAttrs(module_input, &.{.{ "dir", testing.str(value) }}), try t.ctx.print("{s}, got '{s}'", .{ message, value }));
    }
    try t.expectFailure(@This(), try t.withAttrs(module_input, &.{.{ "dir", .{ .bool = true } }}), message);
    _ = try t.run(@This(), try t.withAttrs(module_input, &.{.{ "dir", testing.str("v.1/node_modules_x/sindri-out-2") }}));
    try t.expectFailure(@This(), .{ .name = "modules-vendor" }, "deps must include a terraform_module target (it provides TerraformModuleInfo)");
}
