const std = @import("std");
const root = @import("root.zig");
const attr = @import("attr.zig");
const cmd_mod = @import("cmd.zig");
const action = @import("action.zig");
const target = @import("target.zig");
const store_mod = @import("store.zig");
const Context = root.Context;
const Error = root.Error;
const Input = root.Input;
const Output = root.Output;
const Provider = root.Provider;
const EnvVar = root.EnvVar;
const Cmd = cmd_mod.Cmd;
const Arg = cmd_mod.Arg;
const Step = action.Step;

pub const provider_name = "TerraformModuleInfo";

pub const store_plugin = "terraform";

pub const store_role = "terraform_providers";

pub const lock_name = ".terraform.lock.hcl";

const empty_plugin_dir = "SINDRI_TF_NO_PLUGINS";

pub const Tool = struct { toolchain: []const u8, binary: []const u8 };

pub fn tool(input: Input) Tool {
    return .{ .toolchain = attr.stringOr(input, "toolchain", "opentofu"), .binary = attr.stringOr(input, "binary", "tofu") };
}

pub const Module = struct { dir: []const u8, store: []const u8 };

pub fn moduleProvider(ctx: *Context, m: Module) Error!Provider {
    return .{ .name = provider_name, .fields = try ctx.list(root.ProviderField, &.{
        .{ .key = "dir", .value = .{ .string = m.dir } },
        .{ .key = "store", .value = .{ .string = m.store } },
    }) };
}

pub fn moduleTarget(ctx: *Context, input: Input) Error!Output {
    const has_lock = root.contains(input.srcs, lock_name);
    const m: Module = .{ .dir = if (input.pkg.len == 0) "." else input.pkg, .store = if (has_lock) input.label else "" };
    var out = try target.sourceGroup(ctx, input);
    out.providers = try ctx.concat(Provider, &.{ out.providers, &.{try moduleProvider(ctx, m)} });
    if (!has_lock) {
        out.providers = try ctx.concat(Provider, &.{ out.providers, &.{try store_mod.provider(ctx, .{ .label = input.label, .plugin = store_plugin })} });
        return out;
    }
    return store_mod.addDefinition(ctx, out, try store_mod.define(ctx, input, store_plugin, &.{lock_name}));
}

pub fn module(ctx: *Context, input: Input) Error!Module {
    const found = try target.depProviders(ctx, Module, input, provider_name, decodeModule);
    return switch (found.len) {
        1 => found[0],
        0 => ctx.fail("deps must include a terraform_module target (it provides {s})", .{provider_name}),
        else => ctx.fail("deps must include exactly one terraform_module target, found {d}", .{found.len}),
    };
}

pub fn moduleDir(ctx: *Context, input: Input) Error![]const u8 {
    const dirs = try target.depProviders(ctx, []const u8, input, provider_name, decodeDir);
    return switch (dirs.len) {
        1 => dirs[0],
        0 => ctx.fail("deps must include a terraform_module target (it provides {s})", .{provider_name}),
        else => ctx.fail("deps must include exactly one terraform_module target, found {d}", .{dirs.len}),
    };
}

pub fn inModule(ctx: *Context, t: Tool, dir: []const u8, subcommand: []const u8) Error!Cmd {
    return (try Cmd.init(t.binary).arg(ctx, try ctx.print("-chdir={s}", .{dir}))).arg(ctx, subcommand);
}

pub const tests_dir = "tests";

pub fn testsPath(ctx: *Context, dir: []const u8) Error![]const u8 {
    return vendoredPath(ctx, dir, tests_dir);
}

pub fn fmtCmd(ctx: *Context, t: Tool, dir: []const u8) Error!Cmd {
    return (try (try Cmd.init(t.binary).arg(ctx, "fmt")).rest(ctx)).arg(ctx, dir);
}

pub fn fmtSteps(ctx: *Context, t: Tool, dir: []const u8) Error![]const Step {
    const tests = try (try (try (try Cmd.init(t.binary).arg(ctx, "fmt")).rest(ctx)).flag(ctx, "-recursive")).arg(ctx, try testsPath(ctx, dir));
    return ctx.list(Step, &.{ .{ .run = try fmtCmd(ctx, t, dir) }, try ifTests(ctx, dir, tests) });
}

pub fn fmtCheckSteps(ctx: *Context, t: Tool, dir: []const u8) Error![]const Step {
    const check = try (try (try Cmd.init(t.binary).arg(ctx, "fmt")).flag(ctx, "-check")).flag(ctx, "-diff");
    const tests = try (try check.flag(ctx, "-recursive")).arg(ctx, try testsPath(ctx, dir));
    const done = try (try Cmd.init("printf").arg(ctx, "%s is formatted\\n")).arg(ctx, dir);
    return ctx.list(Step, &.{
        .{ .scratch = try ctx.list([]const u8, &.{"HOME"}) },
        .{ .run = try check.arg(ctx, dir) },
        try ifTests(ctx, dir, tests),
        .{ .run = done },
    });
}

fn ifTests(ctx: *Context, dir: []const u8, cmd: Cmd) Error!Step {
    return .{ .script = .{ .lines = try ctx.list([]const u8, &.{try ctx.print("if [ -d {s} ]; then {s}; fi", .{ try cmd_mod.shellQuote(ctx, try testsPath(ctx, dir)), try cmd.shellLine(ctx) })}) } };
}

pub fn rejectProviders(ctx: *Context, input: Input) Error!void {
    try rejectProvidersFor(ctx, input, "terraform_validate");
}

pub fn rejectProvidersFor(ctx: *Context, input: Input, comptime rule_name: []const u8) Error!void {
    try attr.reject(ctx, input, "providers", "attribute 'providers' was removed: " ++ rule_name ++ " takes the providers from its terraform_module's store, defined by the module's own " ++ lock_name);
}

pub fn validateStores(ctx: *Context, m: Module) Error![]const root.StoreRequest {
    if (m.store.len == 0) return &.{};
    return ctx.list(root.StoreRequest, &.{.{ .role = store_role, .label = m.store }});
}

pub const Modules = union(enum) { not_vendored, vendored: []const u8 };

pub fn modules(ctx: *Context, input: Input) Error!Modules {
    const value = attr.strictString(input, "modules") catch |err| switch (err) {
        error.Absent => return .not_vendored,
        error.NotAString => return ctx.fail("{s}", .{vendorDirError("modules")}),
    };
    return .{ .vendored = try checkedVendorDir(ctx, "modules", value) };
}

pub const default_vendor_dir = "terraform_modules";

pub fn vendorDir(ctx: *Context, input: Input) Error![]const u8 {
    const value = attr.strictString(input, "dir") catch |err| switch (err) {
        error.Absent => return default_vendor_dir,
        error.NotAString => return ctx.fail("{s}", .{vendorDirError("dir")}),
    };
    return checkedVendorDir(ctx, "dir", value);
}

pub fn vendoredPath(ctx: *Context, dir: []const u8, vendored: []const u8) Error![]const u8 {
    if (std.mem.eql(u8, dir, ".")) return vendored;
    return ctx.print("{s}/{s}", .{ dir, vendored });
}

pub fn vendorLabel(ctx: *Context, dir: []const u8) Error![]const u8 {
    if (std.mem.eql(u8, dir, ".")) return "//:modules-vendor";
    return ctx.print("//{s}:modules-vendor", .{dir});
}

pub fn validateSteps(ctx: *Context, t: Tool, dir: []const u8) Error![]const Step {
    return validateStepsWith(ctx, t, .{ .dir = dir, .store = "" }, .not_vendored);
}

pub fn validateStepsWith(ctx: *Context, t: Tool, module_info: Module, m: Modules) Error![]const Step {
    const dir = module_info.dir;
    return ctx.concat(Step, &.{ try offlineInitSteps(ctx, t, module_info, m, "terraform_validate"), &.{
        .{ .run = try (try inModule(ctx, t, dir, "validate")).flag(ctx, "-no-color") },
        .{ .run = try (try Cmd.init("printf").arg(ctx, "%s is valid\\n")).arg(ctx, dir) },
    } });
}

pub fn testStepsWith(ctx: *Context, t: Tool, module_info: Module, m: Modules) Error![]const Step {
    return ctx.concat(Step, &.{ try offlineInitSteps(ctx, t, module_info, m, "terraform_test"), &.{
        .{ .run = try (try inModule(ctx, t, module_info.dir, "test")).flag(ctx, "-no-color") },
    } });
}

pub fn offlineInitSteps(ctx: *Context, t: Tool, module_info: Module, m: Modules, rule_name: []const u8) Error![]const Step {
    const dir = module_info.dir;
    const plain_init = try (try (try (try inModule(ctx, t, dir, "init")).flag(ctx, "-backend=false")).flag(ctx, "-input=false")).flag(ctx, "-no-color");
    const init = switch (m) {
        .not_vendored => plain_init,
        .vendored => try plain_init.flag(ctx, "-get=false"),
    };
    const builtin_scratch: []const []const u8 = &.{ "HOME", "TF_DATA_DIR", empty_plugin_dir };
    const store_scratch: []const []const u8 = &.{ "HOME", "TF_DATA_DIR" };
    var scratch: []const []const u8 = undefined;
    var init_cmd: Cmd = undefined;
    var hint: []const u8 = undefined;
    if (module_info.store.len == 0) {
        scratch = builtin_scratch;
        init_cmd = try builtinInit(ctx, init);
        hint = switch (m) {
            .not_vendored => try offlineHint(ctx, dir, rule_name),
            .vendored => |v| try ctx.print("{s}: init failed offline. {s} {s}", .{ dir, try builtinSentence(ctx, rule_name), try modulesSentence(ctx, dir, v) }),
        };
    } else {
        scratch = store_scratch;
        init_cmd = try storeInit(ctx, init);
        hint = switch (m) {
            .not_vendored => try storeHint(ctx, dir, module_info.store, rule_name),
            .vendored => |v| try ctx.print("{s} {s}", .{ try storeHint(ctx, dir, module_info.store, rule_name), try modulesSentence(ctx, dir, v) }),
        };
    }
    var steps: std.ArrayList(Step) = .empty;
    try steps.append(ctx.arena, .{ .scratch = try ctx.list([]const u8, scratch) });
    switch (m) {
        .not_vendored => {},
        .vendored => |v| {
            const file = try cmd_mod.shellQuote(ctx, try ctx.print("{s}/modules.json", .{try vendoredPath(ctx, dir, v)}));
            try steps.append(ctx.arena, .{ .script = .{ .lines = try ctx.list([]const u8, &.{
                "mkdir -p \"$TF_DATA_DIR/modules\"",
                try ctx.print("[ ! -f {s} ] || cp {s} \"$TF_DATA_DIR/modules/modules.json\"", .{ file, file }),
            }) } });
        },
    }
    try steps.append(ctx.arena, .{ .script = .{
        .lines = try ctx.list([]const u8, &.{try ctx.print("if ! {s}; then printf '%s\\n' \"$sindri_offline\" >&2; exit 1; fi", .{try init_cmd.shellLine(ctx)})}),
        .vars = try ctx.list(action.ScriptVar, &.{.{ .name = "sindri_offline", .value = .{ .lit = hint } }}),
    } });
    return steps.items;
}

pub fn vendorSteps(ctx: *Context, t: Tool, dir: []const u8, vendored: []const u8) Error![]const Step {
    const path = try vendoredPath(ctx, dir, vendored);
    const q = try cmd_mod.shellQuote(ctx, path);
    const escaped = try std.mem.replaceOwned(u8, ctx.arena, vendored, "/", "\\/");
    const rewrite = try ctx.print("s/\"Dir\":\"\\/[^\"]*\\/sindri-tf-data\\/modules\\//\"Dir\":\"{s}\\//g", .{escaped});
    const get = try (try inModule(ctx, t, dir, "get")).rest(ctx);
    return ctx.list(Step, &.{
        .{ .temp_dir = "sindri_tmp" },
        .{ .script = .{ .lines = try ctx.list([]const u8, &.{
            "sindri_tmp=\"$(cd \"$sindri_tmp\" && pwd -P)\"",
            "export TF_DATA_DIR=\"$sindri_tmp/sindri-tf-data\"",
            try ctx.print("{s} >&2", .{try get.shellLine(ctx)}),
            "sindri_m=\"$TF_DATA_DIR/modules\"",
            "find \"$sindri_m\" -name '.*' -prune -exec rm -rf {} +",
            "sindri_links=\"$(cd \"$sindri_m\" && find . -type l)\"",
            "if [ -n \"$sindri_links\" ]; then",
            try ctx.print("  printf '%s: left unchanged: the downloaded modules hold symbolic links, and a vendored link would make Sindri read files outside the tree:\\n%s\\n' {s} \"$sindri_links\" >&2", .{q}),
            "  exit 1",
            "fi",
            try ctx.print("sindri_json=\"$(sed {s} \"$sindri_m/modules.json\")\"", .{try cmd_mod.shellQuote(ctx, rewrite)}),
            "printf '%s\\n' \"$sindri_json\" >\"$sindri_m/modules.json\"",
            try ctx.print("sindri_n=\"$(tr '{{' '\\n' <\"$sindri_m/modules.json\" | grep -c {s} || :)\"", .{try cmd_mod.shellQuote(ctx, try ctx.print("\"Dir\":\"{s}/", .{vendored}))}),
            "if [ \"${SINDRI_DRY_RUN:-}\" = 1 ]; then",
            try ctx.print("  printf '%s: sindri run --dry-run: would vendor %s module(s); left unchanged\\n' {s} \"$sindri_n\" >&2", .{q}),
            "  exit 0",
            "fi",
            try ctx.print("sindri_parent=\"$(dirname {s})\"", .{q}),
            "mkdir -p \"$sindri_parent\"",
            "sindri_stage=\"$(mktemp -d \"$sindri_parent/.sindri-vendor.XXXXXX\")\"",
            "trap 'rm -rf \"$sindri_tmp\" \"$sindri_stage\"' EXIT",
            "mv \"$sindri_m\" \"$sindri_stage/modules\"",
            try ctx.print("rm -rf {s}", .{q}),
            try ctx.print("mv \"$sindri_stage/modules\" {s}", .{q}),
            try ctx.print("printf '%s: vendored %s module(s); commit it\\n' {s} \"$sindri_n\"", .{q}),
        }) } },
    });
}

pub fn vendorTarget(ctx: *Context, input: Input) Error!Output {
    const dir = try moduleDir(ctx, input);
    const vendored = try vendorDir(ctx, input);
    const t = tool(input);
    const out = try target.runTarget(ctx, input, .{
        .entrypoint = try action.render(ctx, try vendorSteps(ctx, t, dir, vendored), .workspace),
        .pass_through_env = &.{"*"},
        .toolchains = try ctx.list([]const u8, &.{t.toolchain}),
    });
    return target.asPublish(ctx, out);
}

pub const offline_env = [_]EnvVar{
    .{ .key = "TF_IN_AUTOMATION", .value = "1" },
    .{ .key = "TF_INPUT", .value = "0" },
    .{ .key = "CHECKPOINT_DISABLE", .value = "1" },
    .{ .key = "TF_REGISTRY_DISCOVERY_RETRY", .value = "0" },
    .{ .key = "HTTPS_PROXY", .value = "http://127.0.0.1:9" },
    .{ .key = "HTTP_PROXY", .value = "http://127.0.0.1:9" },
    .{ .key = "NO_PROXY", .value = "" },
    .{ .key = "GIT_ALLOW_PROTOCOL", .value = "none" },
};

pub fn cachedCheck(ctx: *Context, input: Input, t: Tool, steps: []const Step, env: []const EnvVar) Error!Output {
    return cachedCheckWith(ctx, input, try ctx.list([]const u8, &.{t.toolchain}), &.{}, steps, env);
}

pub fn cachedCheckWith(ctx: *Context, input: Input, toolchains: []const []const u8, stores: []const root.StoreRequest, steps: []const Step, env: []const EnvVar) Error!Output {
    return target.asCheck(ctx, try cachedAction(ctx, input, toolchains, stores, steps, env));
}

pub fn cachedTestWith(ctx: *Context, input: Input, toolchains: []const []const u8, stores: []const root.StoreRequest, steps: []const Step, env: []const EnvVar) Error!Output {
    return target.asTest(ctx, try cachedAction(ctx, input, toolchains, stores, steps, env));
}

fn cachedAction(ctx: *Context, input: Input, toolchains: []const []const u8, stores: []const root.StoreRequest, steps: []const Step, env: []const EnvVar) Error!Output {
    var a = try (try (try action.Action.init(0).steps(ctx, steps)).toolchains(ctx, toolchains)).stores(ctx, stores);
    for (env) |e| a = try a.env(ctx, e.key, e.value);
    return .{
        .depsets = try ctx.list(root.DepsetDecl, &.{ try target.inputsDepset(ctx, input), .{} }),
        .actions = try ctx.list(root.Action, &.{try a.build(ctx)}),
        .run_spec = .{
            .entrypoint = try action.render(ctx, &.{}, .workspace),
            .pass_through_env = &.{ "PATH", "HOME", "TMPDIR" },
            .input_depset = 1,
        },
        .providers = try ctx.list(Provider, &.{try target.defaultInfo(ctx, 1)}),
    };
}

pub const Change = enum { plan, apply, destroy };

pub fn changeSteps(ctx: *Context, t: Tool, dir: []const u8, change: Change) Error![]const Step {
    const plan = try inModule(ctx, t, dir, "plan");
    const init: Step = .{ .run_to_stderr = try inModule(ctx, t, dir, "init") };
    return switch (change) {
        .plan => ctx.list(Step, &.{ init, .{ .run = try plan.rest(ctx) } }),
        .apply => ctx.list(Step, &.{ init, try planOnDryRun(ctx, plan, try inModule(ctx, t, dir, "apply")) }),
        .destroy => ctx.list(Step, &.{ init, try planOnDryRun(ctx, try plan.flag(ctx, "-destroy"), try inModule(ctx, t, dir, "destroy")) }),
    };
}

pub fn changeTarget(ctx: *Context, input: Input, change: Change) Error!Output {
    const dir = try moduleDir(ctx, input);
    const t = tool(input);
    const out = try target.runTarget(ctx, input, .{
        .entrypoint = try action.render(ctx, try changeSteps(ctx, t, dir, change), .workspace),
        .pass_through_env = &.{"*"},
        .toolchains = try ctx.list([]const u8, &.{t.toolchain}),
        .locks = try ctx.list([]const u8, &.{try ctx.print("terraform:{s}", .{dir})}),
    });
    return if (change == .plan) out else target.asPublish(ctx, out);
}

fn builtinInit(ctx: *Context, init: Cmd) Error!Cmd {
    return init.args(ctx, &.{Arg.optEqOf("-plugin-dir", .{ .env = empty_plugin_dir })});
}

fn storeInit(ctx: *Context, init: Cmd) Error!Cmd {
    return (try init.flag(ctx, "-lockfile=readonly")).args(ctx, &.{Arg.optEqOf("-plugin-dir", .{ .toolchain = store_role })});
}

fn builtinSentence(ctx: *Context, rule_name: []const u8) Error![]const u8 {
    return ctx.print("{s} runs in Sindri's sandbox without network: it supports built-in providers (such as terraform_data) and does not download providers.", .{rule_name});
}

fn modulesSentence(ctx: *Context, dir: []const u8, vendored: []const u8) Error![]const u8 {
    return ctx.print("It takes the module's remote modules from {s}, vendored by `sindri run {s}`; when tofu reports a module not installed or changed requirements, run it and commit the result.", .{ try vendoredPath(ctx, dir, vendored), try vendorLabel(ctx, dir) });
}

fn checkedVendorDir(ctx: *Context, comptime key: []const u8, value: []const u8) Error![]const u8 {
    if (validVendorDir(value)) return value;
    return ctx.fail("{s}, got '{s}'", .{ vendorDirError(key), value });
}

fn validVendorDir(value: []const u8) bool {
    for (value) |b| switch (b) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-', '/' => {},
        else => return false,
    };
    var parts = std.mem.splitScalar(u8, value, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part[0] == '.' or std.mem.eql(u8, part, "node_modules") or std.mem.eql(u8, part, "sindri-out")) return false;
    }
    return true;
}

fn vendorDirError(comptime key: []const u8) []const u8 {
    return "attribute '" ++ key ++ "' must be a relative path inside the module directory: letters, digits, '.', '_', '-' and '/', with no empty components, none starting with '.' and none named node_modules or sindri-out, which Sindri skips";
}

fn offlineHint(ctx: *Context, dir: []const u8, rule_name: []const u8) Error![]const u8 {
    return ctx.print("{s}: init failed offline. {s} runs in Sindri's sandbox without network: it supports built-in providers (such as terraform_data) and local modules, and does not download providers or remote modules.", .{ dir, rule_name });
}

fn storeHint(ctx: *Context, dir: []const u8, label: []const u8, rule_name: []const u8) Error![]const u8 {
    return ctx.print("{s}: init failed offline. {s} takes the module's providers from the store {s} defines from {s}; a lock that no longer matches required_providers must be updated with tofu init -upgrade or tofu providers lock and committed.", .{ dir, rule_name, label, try vendoredPath(ctx, dir, lock_name) });
}

fn planOnDryRun(ctx: *Context, plan: Cmd, change: Cmd) Error!Step {
    return .{ .script = .{ .lines = try ctx.list([]const u8, &.{
        "if [ \"${SINDRI_DRY_RUN:-}\" = 1 ]; then",
        "  printf '%s\\n' 'sindri run --dry-run: planning only' >&2",
        "  for sindri_a in \"$@\"; do",
        "    shift",
        "    case \"$sindri_a\" in -auto-approve | -auto-approve=* | --auto-approve | --auto-approve=*) ;; *) set -- \"$@\" \"$sindri_a\" ;; esac",
        "  done",
        try ctx.print("  {s}", .{try (try plan.rest(ctx)).execLine(ctx)}),
        "fi",
        try (try change.rest(ctx)).execLine(ctx),
    }) } };
}

fn decodeDir(p: Provider) ?[]const u8 {
    const v = target.providerField(p, "dir") orelse return null;
    return if (v == .string) v.string else null;
}

fn decodeModule(p: Provider) ?Module {
    const dir = target.providerField(p, "dir") orelse return null;
    const store = target.providerField(p, "store") orelse return null;
    if (dir != .string or store != .string) return null;
    return .{ .dir = dir.string, .store = store.string };
}

const testing = @import("testing.zig");

fn moduleDep(comptime label: []const u8, comptime dir: []const u8) root.Dep {
    return .{ .label = label, .providers = &.{
        .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 4 } }} },
        .{ .name = provider_name, .fields = &.{ .{ .key = "dir", .value = .{ .string = dir } }, .{ .key = "store", .value = .{ .string = "" } } } },
    } };
}

test "moduleDir finds the one terraform_module dep" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const other: root.Dep = .{ .label = "//:other", .providers = &.{.{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 1 } }} }} };
    try std.testing.expectEqualStrings("infra/live", try moduleDir(ctx, .{ .deps = &.{ other, moduleDep("//infra/live:live", "infra/live") } }));
    try std.testing.expectError(error.RuleFailed, moduleDir(ctx, .{}));
    try std.testing.expectEqualStrings("deps must include a terraform_module target (it provides TerraformModuleInfo)", ctx.message);
    try std.testing.expectError(error.RuleFailed, moduleDir(ctx, .{ .deps = &.{ moduleDep("//a:a", "a"), moduleDep("//b:b", "b") } }));
    try std.testing.expectEqualStrings("deps must include exactly one terraform_module target, found 2", ctx.message);
    try std.testing.expectError(error.RuleFailed, moduleDir(ctx, .{ .deps = &.{.{ .label = "//a:bad", .providers = &.{.{ .name = "TerraformModuleInfo" }} }} }));
    try std.testing.expectEqualStrings("dep //a:bad has a malformed TerraformModuleInfo provider", ctx.message);
}

test "a module names its directory, '.' for the root, and defines the store only from its own lock file" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const live: Input = .{ .label = "//infra/live:live", .pkg = "infra/live", .name = "live", .srcs = &.{ ".terraform.lock.hcl", "main.tf" }, .src_artifact_ids = &.{ 1, 2 } };
    const out = try moduleTarget(ctx, live);
    try std.testing.expectEqualDeep(root.StoreDef{ .plugin = "terraform", .lockfiles = &.{"infra/live/.terraform.lock.hcl"} }, out.store.?);
    const consumer: Input = .{ .deps = &.{.{ .label = live.label, .providers = out.providers }} };
    const m = try module(ctx, consumer);
    try std.testing.expectEqualDeep(Module{ .dir = "infra/live", .store = "//infra/live:live" }, m);
    try std.testing.expectEqualDeep(@as([]const root.StoreRequest, &.{.{ .role = "terraform_providers", .label = "//infra/live:live" }}), try validateStores(ctx, m));

    var at_root = live;
    at_root.label = "//:root";
    at_root.pkg = "";
    try std.testing.expectEqualDeep(root.StoreDef{ .plugin = "terraform", .lockfiles = &.{".terraform.lock.hcl"} }, (try moduleTarget(ctx, at_root)).store.?);

    var nested_lock = live;
    nested_lock.srcs = &.{ "sub/.terraform.lock.hcl", "main.tf" };
    const bare = try moduleTarget(ctx, nested_lock);
    try std.testing.expectEqual(@as(?root.StoreDef, null), bare.store);
    try std.testing.expectEqualDeep(store_mod.StoreInfo{ .label = "//infra/live:live", .plugin = "terraform" }, store_mod.decode(bare.providers[2]).?);
    const bare_module = try module(ctx, .{ .deps = &.{.{ .label = live.label, .providers = bare.providers }} });
    try std.testing.expectEqualDeep(Module{ .dir = "infra/live", .store = "" }, bare_module);
    try std.testing.expectEqual(@as(usize, 0), (try validateStores(ctx, bare_module)).len);
}

test "a TerraformModuleInfo without a store field is malformed" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try std.testing.expectError(error.RuleFailed, module(&t.ctx, .{ .deps = &.{.{ .label = "//a:old", .providers = &.{.{ .name = provider_name, .fields = &.{.{ .key = "dir", .value = .{ .string = "a" } }} }} }} }));
    try std.testing.expectEqualStrings("dep //a:old has a malformed TerraformModuleInfo provider", t.ctx.message);
}

test "tool defaults to OpenTofu and builds fmt and in-module commands" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const tf = tool(try t.withAttrs(.{}, &.{ .{ "toolchain", testing.str("terraform") }, .{ "binary", testing.str("terraform") } }));
    try std.testing.expectEqualDeep(Tool{ .toolchain = "opentofu", .binary = "tofu" }, tool(.{}));
    try std.testing.expectEqualDeep(Tool{ .toolchain = "terraform", .binary = "terraform" }, tf);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "terraform", "fmt", "$@", "infra/live" }), try (try fmtCmd(ctx, tf, "infra/live")).render(ctx));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "terraform", "-chdir=infra/live", "plan" }), try (try inModule(ctx, tf, "infra/live", "plan")).render(ctx));
}
