const std = @import("std");
const sr = @import("sindri_rule");
const tf = sr.terraform;

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    try tf.rejectProviders(ctx, input);
    const module = try tf.module(ctx, input);
    const t = tf.tool(input);
    const m = try tf.modules(ctx, input);
    return tf.cachedCheckWith(ctx, input, try ctx.list([]const u8, &.{t.toolchain}), try tf.validateStores(ctx, module), try tf.validateStepsWith(ctx, t, module, m), &tf.offline_env);
}

const testing = sr.testing;

fn moduleInputWith(comptime pkg: []const u8, comptime dir: []const u8, comptime store: []const u8) sr.Input {
    return .{ .pkg = pkg, .name = "validate", .deps = &.{.{ .label = "//" ++ pkg ++ ":live", .providers = &.{
        .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 4 } }} },
        .{ .name = "TerraformModuleInfo", .fields = &.{ .{ .key = "dir", .value = .{ .string = dir } }, .{ .key = "store", .value = .{ .string = store } } } },
        .{ .name = "StoreInfo", .fields = &.{ .{ .key = "label", .value = .{ .string = "//" ++ pkg ++ ":live" } }, .{ .key = "plugin", .value = .{ .string = "terraform" } } } },
    } }} };
}

const module_input = moduleInputWith("infra/live", "infra/live", "");
const root_input = moduleInputWith("", ".", "");
const locked_input = moduleInputWith("infra/live", "infra/live", "//infra/live:live");

const tf_attrs = [_]struct { []const u8, sr.Value }{ .{ "toolchain", testing.str("terraform") }, .{ "binary", testing.str("terraform") } };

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

test "validate inits offline with no plugins and validates the module" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), module_input);
    const a = out.actions[0];
    try std.testing.expectEqualStrings(
        \\set -eu
        \\export TMPDIR=/tmp HOME="$PWD/.sindri-home" TF_DATA_DIR="$PWD/.sindri-tf-data-dir" SINDRI_TF_NO_PLUGINS="$PWD/.sindri-sindri-tf-no-plugins"
        \\mkdir -p "$HOME" "$TF_DATA_DIR" "$SINDRI_TF_NO_PLUGINS"
        \\sindri_offline='infra/live: init failed offline. terraform_validate runs in Sindri'\''s sandbox without network: it supports built-in providers (such as terraform_data) and local modules, and does not download providers or remote modules.'
        \\if ! 'tofu' '-chdir=infra/live' 'init' '-backend=false' '-input=false' '-no-color' '-plugin-dir='"$SINDRI_TF_NO_PLUGINS"; then printf '%s\n' "$sindri_offline" >&2; exit 1; fi
        \\'tofu' '-chdir=infra/live' 'validate' '-no-color'
        \\'printf' '%s is valid\n' 'infra/live'
    , scriptOf(out));
    try std.testing.expectEqual(@as(usize, 0), a.outputs.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"opentofu"}), a.toolchains);
    try std.testing.expect(hasEnv(a.env, "PATH", "/usr/bin:/bin"));
    try std.testing.expect(hasEnv(a.env, "HTTPS_PROXY", "http://127.0.0.1:9"));
    try std.testing.expect(hasEnv(a.env, "GIT_ALLOW_PROTOCOL", "none"));
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);

    const with_tf = try t.run(@This(), try t.withAttrs(module_input, &tf_attrs));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"terraform"}), with_tf.actions[0].toolchains);
    try expectContains(scriptOf(with_tf), "'terraform' '-chdir=infra/live' 'init' '-backend=false'");
    try expectContains(scriptOf(with_tf), "'terraform' '-chdir=infra/live' 'validate' '-no-color'");
}

test "validate mounts the store its module defines from its own lock file as terraform_providers" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), locked_input);
    const a = out.actions[0];
    try std.testing.expectEqualStrings(
        \\set -eu
        \\export TMPDIR=/tmp HOME="$PWD/.sindri-home" TF_DATA_DIR="$PWD/.sindri-tf-data-dir"
        \\mkdir -p "$HOME" "$TF_DATA_DIR"
        \\sindri_offline='infra/live: init failed offline. terraform_validate takes the module'\''s providers from the store //infra/live:live defines from infra/live/.terraform.lock.hcl; a lock that no longer matches required_providers must be updated with tofu init -upgrade or tofu providers lock and committed.'
        \\if ! 'tofu' '-chdir=infra/live' 'init' '-backend=false' '-input=false' '-no-color' '-lockfile=readonly' '-plugin-dir='"$SINDRI_TOOLCHAIN_TERRAFORM_PROVIDERS"; then printf '%s\n' "$sindri_offline" >&2; exit 1; fi
        \\'tofu' '-chdir=infra/live' 'validate' '-no-color'
        \\'printf' '%s is valid\n' 'infra/live'
    , scriptOf(out));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"opentofu"}), a.toolchains);
    try std.testing.expectEqualDeep(@as([]const sr.StoreRequest, &.{.{ .role = "terraform_providers", .label = "//infra/live:live" }}), a.stores);
    try std.testing.expect(hasEnv(a.env, "HTTPS_PROXY", "http://127.0.0.1:9"));
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);

    const with_tf = try t.run(@This(), try t.withAttrs(locked_input, &tf_attrs));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"terraform"}), with_tf.actions[0].toolchains);
    try expectContains(scriptOf(with_tf), "'terraform' '-chdir=infra/live' 'init' '-backend=false' '-input=false' '-no-color' '-lockfile=readonly' '-plugin-dir='\"$SINDRI_TOOLCHAIN_TERRAFORM_PROVIDERS\"");

    try std.testing.expectEqual(@as(usize, 0), (try t.run(@This(), module_input)).actions[0].stores.len);
}

test "the providers attribute is gone" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try t.withAttrs(module_input, &.{.{ "providers", testing.str("tf_live") }}), "attribute 'providers' was removed: terraform_validate takes the providers from its terraform_module's store, defined by the module's own .terraform.lock.hcl");
}

test "validate takes vendored remote modules" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try t.withAttrs(module_input, &.{.{ "modules", testing.str("terraform_modules") }}));
    try std.testing.expectEqualStrings(
        \\set -eu
        \\export TMPDIR=/tmp HOME="$PWD/.sindri-home" TF_DATA_DIR="$PWD/.sindri-tf-data-dir" SINDRI_TF_NO_PLUGINS="$PWD/.sindri-sindri-tf-no-plugins"
        \\mkdir -p "$HOME" "$TF_DATA_DIR" "$SINDRI_TF_NO_PLUGINS"
        \\mkdir -p "$TF_DATA_DIR/modules"
        \\[ ! -f 'infra/live/terraform_modules/modules.json' ] || cp 'infra/live/terraform_modules/modules.json' "$TF_DATA_DIR/modules/modules.json"
        \\sindri_offline='infra/live: init failed offline. terraform_validate runs in Sindri'\''s sandbox without network: it supports built-in providers (such as terraform_data) and does not download providers. It takes the module'\''s remote modules from infra/live/terraform_modules, vendored by `sindri run //infra/live:modules-vendor`; when tofu reports a module not installed or changed requirements, run it and commit the result.'
        \\if ! 'tofu' '-chdir=infra/live' 'init' '-backend=false' '-input=false' '-no-color' '-get=false' '-plugin-dir='"$SINDRI_TF_NO_PLUGINS"; then printf '%s\n' "$sindri_offline" >&2; exit 1; fi
        \\'tofu' '-chdir=infra/live' 'validate' '-no-color'
        \\'printf' '%s is valid\n' 'infra/live'
    , scriptOf(out));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"opentofu"}), out.actions[0].toolchains);
    try std.testing.expect(hasEnv(out.actions[0].env, "GIT_ALLOW_PROTOCOL", "none"));
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);

    const store = scriptOf(try t.run(@This(), try t.withAttrs(locked_input, &.{.{ "modules", testing.str("vendor/tf") }})));
    try expectContains(store, "'tofu' '-chdir=infra/live' 'init' '-backend=false' '-input=false' '-no-color' '-get=false' '-lockfile=readonly' '-plugin-dir='\"$SINDRI_TOOLCHAIN_TERRAFORM_PROVIDERS\"");
    try expectContains(store, "[ ! -f 'infra/live/vendor/tf/modules.json' ] || cp 'infra/live/vendor/tf/modules.json' \"$TF_DATA_DIR/modules/modules.json\"");
    try expectContains(store, "sindri_offline='infra/live: init failed offline. terraform_validate takes the module'\\''s providers from the store //infra/live:live defines from infra/live/.terraform.lock.hcl; a lock that no longer matches required_providers must be updated with tofu init -upgrade or tofu providers lock and committed. It takes the module'\\''s remote modules from infra/live/vendor/tf, vendored by `sindri run //infra/live:modules-vendor`;");

    const at_root = scriptOf(try t.run(@This(), try t.withAttrs(root_input, &.{.{ "modules", testing.str("terraform_modules") }})));
    try expectContains(at_root, "[ ! -f 'terraform_modules/modules.json' ] || cp 'terraform_modules/modules.json' ");
    try expectContains(at_root, "'tofu' '-chdir=.' 'init'");
    try expectContains(at_root, "sindri_offline='.: init failed offline.");
    try expectContains(at_root, "remote modules from terraform_modules, vendored by `sindri run //:modules-vendor`;");
}

test "validate rejects a modules path outside the module and needs a module" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const message = "attribute 'modules' must be a relative path inside the module directory: letters, digits, '.', '_', '-' and '/', with no empty components, none starting with '.' and none named node_modules or sindri-out, which Sindri skips";
    for ([_][]const u8{ "", "/abs", "../up", "a/../b", "a//b", "./a", "a/", "a b", "a|b", ".modules", "a/.b", "node_modules/x", "sindri-out" }) |value| {
        try t.expectFailure(@This(), try t.withAttrs(module_input, &.{.{ "modules", testing.str(value) }}), try t.ctx.print("{s}, got '{s}'", .{ message, value }));
    }
    try t.expectFailure(@This(), try t.withAttrs(module_input, &.{.{ "modules", .{ .bool = true } }}), message);
    try t.expectFailure(@This(), .{ .name = "validate" }, "deps must include a terraform_module target (it provides TerraformModuleInfo)");
}
