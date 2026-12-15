const std = @import("std");
const sr = @import("sindri_rule");
const tf = sr.terraform;

pub const declared_providers = .{ "DefaultInfo", "TestInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try tf.rejectProvidersFor(ctx, input, "terraform_test");
    const module = try tf.module(ctx, input);
    const t = tf.tool(input);
    const m = try tf.modules(ctx, input);
    return tf.cachedTestWith(ctx, input, try ctx.list([]const u8, &.{t.toolchain}), try tf.validateStores(ctx, module), try tf.testStepsWith(ctx, t, module, m), &tf.offline_env);
}

const testing = sr.testing;

fn moduleInputWith(comptime pkg: []const u8, comptime dir: []const u8, comptime store: []const u8) sr.Input {
    return .{ .pkg = pkg, .name = "test", .srcs = &.{ "tests/main.tftest.hcl", "tests/fixtures/user-data.sh" }, .src_artifact_ids = &.{ 7, 8 }, .deps = &.{.{ .label = "//" ++ pkg ++ ":live", .providers = &.{
        .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 4 } }} },
        .{ .name = "TerraformModuleInfo", .fields = &.{ .{ .key = "dir", .value = .{ .string = dir } }, .{ .key = "store", .value = .{ .string = store } } } },
        .{ .name = "StoreInfo", .fields = &.{ .{ .key = "label", .value = .{ .string = "//" ++ pkg ++ ":live" } }, .{ .key = "plugin", .value = .{ .string = "terraform" } } } },
    } }} };
}

const module_input = moduleInputWith("infra/live", "infra/live", "");
const root_input = moduleInputWith("", ".", "");
const locked_input = moduleInputWith("infra/live", "infra/live", "//infra/live:live");

fn scriptOf(out: sr.Output) []const u8 {
    if (out.actions.len != 1 or out.actions[0].argv.len != 4) return "";
    return out.actions[0].argv[2];
}

fn hasEnv(env: []const sr.EnvVar, key: []const u8, value: []const u8) bool {
    for (env) |e| if (std.mem.eql(u8, e.key, key) and std.mem.eql(u8, e.value, value)) return true;
    return false;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("missing: {s}\nin: {s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

test "test inits offline from the module's store and runs tofu test in a cached test action" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), locked_input);
    const a = out.actions[0];
    try std.testing.expectEqualStrings(
        \\set -eu
        \\export TMPDIR=/tmp HOME="$PWD/.sindri-home" TF_DATA_DIR="$PWD/.sindri-tf-data-dir"
        \\mkdir -p "$HOME" "$TF_DATA_DIR"
        \\sindri_offline='infra/live: init failed offline. terraform_test takes the module'\''s providers from the store //infra/live:live defines from infra/live/.terraform.lock.hcl; a lock that no longer matches required_providers must be updated with tofu init -upgrade or tofu providers lock and committed.'
        \\if ! 'tofu' '-chdir=infra/live' 'init' '-backend=false' '-input=false' '-no-color' '-lockfile=readonly' '-plugin-dir='"$SINDRI_TOOLCHAIN_TERRAFORM_PROVIDERS"; then printf '%s\n' "$sindri_offline" >&2; exit 1; fi
        \\'tofu' '-chdir=infra/live' 'test' '-no-color'
    , scriptOf(out));
    try std.testing.expectEqual(@as(usize, 0), a.outputs.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"opentofu"}), a.toolchains);
    try std.testing.expectEqualDeep(@as([]const sr.StoreRequest, &.{.{ .role = "terraform_providers", .label = "//infra/live:live" }}), a.stores);
    try std.testing.expect(hasEnv(a.env, "PATH", "/usr/bin:/bin"));
    try std.testing.expect(hasEnv(a.env, "HTTPS_PROXY", "http://127.0.0.1:9"));
    try std.testing.expect(hasEnv(a.env, "GIT_ALLOW_PROTOCOL", "none"));
    try std.testing.expectEqualStrings("DefaultInfo", out.providers[0].name);
    try std.testing.expectEqualStrings("TestInfo", out.providers[1].name);
    try std.testing.expectEqual(@as(usize, 2), out.providers.len);
}

test "test takes its own test files and the module's files as inputs" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), module_input);
    try std.testing.expectEqualDeep(@as([]const sr.DepsetDecl, &.{ .{ .direct = &.{ 7, 8 }, .transitive = &.{4} }, .{} }), out.depsets);
    try std.testing.expectEqual(@as(u64, 0), out.actions[0].input_depset);
}

test "test without a store inits with an empty plugin dir, and takes toolchain and binary" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), module_input);
    try std.testing.expectEqual(@as(usize, 0), out.actions[0].stores.len);
    try expectContains(scriptOf(out), "sindri_offline='infra/live: init failed offline. terraform_test runs in Sindri'\\''s sandbox without network: it supports built-in providers (such as terraform_data) and local modules, and does not download providers or remote modules.'");
    try expectContains(scriptOf(out), "'-plugin-dir='\"$SINDRI_TF_NO_PLUGINS\"");

    const with_tf = try t.run(@This(), try t.withAttrs(locked_input, &.{ .{ "toolchain", testing.str("terraform") }, .{ "binary", testing.str("terraform") } }));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"terraform"}), with_tf.actions[0].toolchains);
    try expectContains(scriptOf(with_tf), "'terraform' '-chdir=infra/live' 'init' '-backend=false' '-input=false' '-no-color' '-lockfile=readonly'");
    try expectContains(scriptOf(with_tf), "'terraform' '-chdir=infra/live' 'test' '-no-color'");

    const at_root = scriptOf(try t.run(@This(), root_input));
    try expectContains(at_root, "'tofu' '-chdir=.' 'test' '-no-color'");
}

test "test takes vendored remote modules" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const script = scriptOf(try t.run(@This(), try t.withAttrs(locked_input, &.{.{ "modules", testing.str("terraform_modules") }})));
    try expectContains(script, "[ ! -f 'infra/live/terraform_modules/modules.json' ] || cp 'infra/live/terraform_modules/modules.json' \"$TF_DATA_DIR/modules/modules.json\"");
    try expectContains(script, "'tofu' '-chdir=infra/live' 'init' '-backend=false' '-input=false' '-no-color' '-get=false' '-lockfile=readonly'");
    try expectContains(script, "It takes the module'\\''s remote modules from infra/live/terraform_modules, vendored by `sindri run //infra/live:modules-vendor`;");
}

test "test refuses providers and a bad modules path, and needs a module" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try t.withAttrs(module_input, &.{.{ "providers", testing.str("tf_live") }}), "attribute 'providers' was removed: terraform_test takes the providers from its terraform_module's store, defined by the module's own .terraform.lock.hcl");
    try t.expectFailure(@This(), try t.withAttrs(module_input, &.{.{ "modules", testing.str("../up") }}), "attribute 'modules' must be a relative path inside the module directory: letters, digits, '.', '_', '-' and '/', with no empty components, none starting with '.' and none named node_modules or sindri-out, which Sindri skips, got '../up'");
    try t.expectFailure(@This(), .{ .name = "test" }, "deps must include a terraform_module target (it provides TerraformModuleInfo)");
}
