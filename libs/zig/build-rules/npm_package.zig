const std = @import("std");
const sr = @import("sindri_rule");
const attr = sr.attr;
const target = sr.target;
const bun = sr.bun;
const npm = sr.npm;
const Cmd = sr.cmd.Cmd;
const Arg = sr.cmd.Arg;
const Step = sr.action.Step;
const Action = sr.action.Action;

pub const declared_providers = .{ "DefaultInfo", "NpmPackageInfo" };

pub const make_writable_lines = sr.action.scriptLines(
    \\find "$PKG_DIR" -name node_modules -prune -o -type f ! -perm -u+w -print | while IFS= read -r f; do
    \\  cp "$f" "$f.sindri-w" && chmod u+w "$f.sindri-w" && mv -f "$f.sindri-w" "$f"
    \\done
);

pub const no_arguments_lines = sr.action.scriptLines(
    \\if [ "$#" -ne 0 ]; then echo "npm_package takes no arguments after --" >&2; exit 2; fi
);

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const package_name = try attr.requiredString(ctx, input, "package_name");
    const policy_label = if (attr.string(input, "policy")) |label|
        try qualifyLabel(ctx, input, label)
    else
        return ctx.fail("missing required attribute 'policy': the label of this workspace's npm policy module, also listed in deps", .{});
    const policy_dep = for (input.deps) |d| {
        if (std.mem.eql(u8, d.label, policy_label)) break d;
    } else return ctx.fail("deps must include {s} (the npm policy named by 'policy')", .{policy_label});
    var policy_input = input;
    policy_input.srcs = &.{};
    policy_input.deps = try ctx.list(sr.Dep, &.{policy_dep});
    const paths = try target.inputExecPaths(ctx, policy_input);
    if (paths.len != 1) return ctx.fail("{s} must provide exactly one file (the npm policy module), found {d}", .{ policy_label, paths.len });
    const policy = paths[0];
    var pack_deps: std.ArrayList(sr.Dep) = .empty;
    for (input.deps) |d| if (!std.mem.eql(u8, d.label, policy_label)) try pack_deps.append(ctx.arena, d);
    var pack_input = input;
    pack_input.deps = pack_deps.items;
    const dist = if (input.pkg.len == 0) "dist" else try ctx.print("dist/{s}", .{input.pkg});
    const tarball = try ctx.print("{s}/{s}", .{ dist, try archiveName(ctx, package_name) });
    const pack = try (try (try (try (try Action.init(0)
        .steps(ctx, try bun.actionPrelude(ctx, true)))
        .steps(ctx, try packSteps(ctx, try target.workspacePath(ctx, input, "."), package_name, tarball)))
        .toolchains(ctx, &bun.toolchains))
        .stores(ctx, try bun.installStores(ctx, pack_input)))
        .build(ctx);
    const checks = try (try (try Cmd.init("bun").args(ctx, &.{
        .{ .toolchain_path = .{ .name = "rule_scripts", .path = "npm-package-checks.ts" } },
        Arg.optOf("--policy", .{ .in = policy }),
    })).input(ctx, tarball)).arg(ctx, package_name);
    const check = try (try (try Action.init(1)
        .steps(ctx, &.{ .{ .scratch = &.{"HOME"} }, .{ .run = checks } }))
        .toolchains(ctx, &(bun.toolchains ++ .{"rule_scripts"})))
        .build(ctx);
    const generated = try ctx.list([]const u8, &.{tarball});
    return .{
        .depsets = try ctx.list(sr.DepsetDecl, &.{
            try target.inputsDepset(ctx, pack_input),
            .{ .generated = generated, .transitive = try target.depFiles(ctx, policy_input) },
            .{ .generated = generated },
        }),
        .actions = try ctx.list(sr.Action, &.{ pack, check }),
        .run_spec = .{
            .entrypoint = try sr.action.render(ctx, try runSteps(ctx, tarball), .workspace),
            .pass_through_env = &bun.pass_through_env,
            .input_depset = 2,
        },
        .providers = try ctx.list(sr.Provider, &.{
            try target.defaultInfo(ctx, 2),
            try npm.provider(ctx, .{ .tarball = tarball, .package_name = package_name, .policy = policy, .publish_files = 1 }),
        }),
    };
}

fn qualifyLabel(ctx: *sr.Context, input: sr.Input, label: []const u8) sr.Error![]const u8 {
    return if (std.mem.startsWith(u8, label, ":")) ctx.print("//{s}{s}", .{ input.pkg, label }) else label;
}

fn archiveName(ctx: *sr.Context, package_name: []const u8) sr.Error![]const u8 {
    const name = if (std.mem.startsWith(u8, package_name, "@")) package_name[1..] else package_name;
    const out = try ctx.arena.dupe(u8, name);
    std.mem.replaceScalar(u8, out, '/', '-');
    return ctx.print("{s}.tgz", .{out});
}

fn packSteps(ctx: *sr.Context, pkg_dir: []const u8, package_name: []const u8, tarball: []const u8) sr.Error![]const Step {
    const build = try (try (try Cmd.init("bun").arg(ctx, "run")).opt(ctx, "--filter", try ctx.print("{s}...", .{package_name}))).arg(ctx, "build");
    const pack = (try (try (try Cmd.init("bun").arg(ctx, "pm")).arg(ctx, "pack")).args(ctx, &.{Arg.optOf("--destination", .{ .env = "NPM_PACK" })})).inDir(pkg_dir);
    return ctx.list(Step, &.{
        .{ .run = build },
        .{ .script = .{ .lines = make_writable_lines, .vars = try ctx.list(sr.action.ScriptVar, &.{.{ .name = "PKG_DIR", .value = .{ .in = pkg_dir } }}) } },
        .{ .scratch = &.{"NPM_PACK"} },
        .{ .run = pack },
        .{ .mkdir_parent = .{ .out = tarball } },
        .{ .only_file = .{ .dir = "$NPM_PACK", .suffix = ".tgz", .dest = .{ .out = tarball } } },
    });
}

fn runSteps(ctx: *sr.Context, tarball: []const u8) sr.Error![]const Step {
    return ctx.list(Step, &.{
        .{ .script = .{ .lines = no_arguments_lines } },
        .{ .copy_to_workspace = try ctx.list([]const u8, &.{tarball}) },
        .{ .run = try Cmd.init("echo").arg(ctx, try ctx.print("npm archive: {s}", .{tarball})) },
    });
}

const testing = sr.testing;

const result_policy = "//:npm-package-policy";
const policy_file = "policy/npm.ts";
const archive = "dist/libs/ts/result/mimiskelda-result.tgz";

fn filesDep(comptime label: []const u8, comptime id: u64) sr.Dep {
    return comptime .{ .label = label, .providers = &.{.{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = id } }} }} };
}

const workspace_dep: sr.Dep = .{ .label = "//:bun-workspace", .providers = &.{
    .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 1 } }} },
    .{ .name = "BunWorkspaceInfo", .fields = &.{.{ .key = "store", .value = .{ .string = "//:bun-workspace" } }} },
} };

const result_deps = [_]sr.Dep{ workspace_dep, filesDep("//libs/ts/result:result", 2), filesDep(result_policy, 9) };

const result_pkg: sr.Input = .{
    .pkg = "libs/ts/result",
    .name = "package",
    .src_artifact_ids = &.{3},
    .deps = &result_deps,
    .depset_files = &.{.{ .key = 9, .value = &.{policy_file} }},
};

fn withResultAttrs(t: *testing.Fixture, input: sr.Input) !sr.Input {
    return t.withAttrs(input, &.{ .{ "package_name", testing.str("@mimiskelda/result") }, .{ "policy", testing.str(result_policy) } });
}

test "packs the package in an action, checks the tarball in another and provides it" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const pack_script = "set -eu\n" ++
        "export TMPDIR=/tmp HOME=\"$PWD/.sindri-home\"\n" ++
        "mkdir -p \"$HOME\"\n" ++
        "for sindri_f in 'package.json' 'bun.lock' 'bunfig.toml'; do\n" ++
        "  [ -f \"$sindri_f\" ] || { printf 'missing input %s: %s\\n' \"$sindri_f\" 'add //:bun-workspace to this target'\\''s deps' >&2; exit 1; }\n" ++
        "done\n" ++
        "BUN_CACHE=\"$PWD/.sindri-bun-cache\"\n" ++
        "mkdir -p \"$BUN_CACHE\"\n" ++
        "link_packages() { [ -e \"$1\" ] || return 0; ln -s \"$@\" \"$BUN_CACHE/\"; }\n" ++
        "link_packages \"$(cd \"$SINDRI_TOOLCHAIN_BUN_PACKAGES\" && pwd)\"/*\n" ++
        "bun install --frozen-lockfile --offline --cache-dir \"$BUN_CACHE\"\n" ++
        "'bun' 'run' '--filter' '@mimiskelda/result...' 'build'\n" ++
        "PKG_DIR='libs/ts/result'\n" ++
        "find \"$PKG_DIR\" -name node_modules -prune -o -type f ! -perm -u+w -print | while IFS= read -r f; do\n" ++
        "  cp \"$f\" \"$f.sindri-w\" && chmod u+w \"$f.sindri-w\" && mv -f \"$f.sindri-w\" \"$f\"\n" ++
        "done\n" ++
        "export TMPDIR=/tmp NPM_PACK=\"$PWD/.sindri-npm-pack\"\n" ++
        "mkdir -p \"$NPM_PACK\"\n" ++
        "(cd 'libs/ts/result' && 'bun' 'pm' 'pack' '--destination' \"$NPM_PACK\")\n" ++
        "mkdir -p \"$(dirname '" ++ archive ++ "')\"\n" ++
        "sindri_only=\n" ++
        "for sindri_f in \"$NPM_PACK\"/*'.tgz'; do\n" ++
        "  [ -f \"$sindri_f\" ] || continue\n" ++
        "  [ -z \"$sindri_only\" ] || { printf 'more than one %s file in %s\\n' '.tgz' \"$NPM_PACK\" >&2; exit 1; }\n" ++
        "  sindri_only=\"$sindri_f\"\n" ++
        "done\n" ++
        "[ -n \"$sindri_only\" ] || { printf 'no %s file in %s\\n' '.tgz' \"$NPM_PACK\" >&2; exit 1; }\n" ++
        "cp \"$sindri_only\" '" ++ archive ++ "'";
    const check_script = "set -eu\nexport TMPDIR=/tmp HOME=\"$PWD/.sindri-home\"\nmkdir -p \"$HOME\"\nexec 'bun' \"$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/npm-package-checks.ts' '--policy' '" ++ policy_file ++ "' '" ++ archive ++ "' '@mimiskelda/result'";
    const out = try t.run(@This(), try withResultAttrs(&t, result_pkg));
    try std.testing.expectEqualDeep(@as([]const sr.DepsetDecl, &.{
        .{ .direct = &.{3}, .transitive = &.{ 1, 2 } },
        .{ .generated = &.{archive}, .transitive = &.{9} },
        .{ .generated = &.{archive} },
    }), out.depsets);
    try std.testing.expectEqual(@as(usize, 2), out.actions.len);
    const pack = out.actions[0];
    const check = out.actions[1];
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", pack_script, "--" }), pack.argv);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{archive}), pack.outputs);
    try std.testing.expectEqual(@as(u64, 0), pack.input_depset);
    try std.testing.expectEqualDeep(@as([]const sr.EnvVar, &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }}), pack.env);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"bun"}), pack.toolchains);
    try std.testing.expectEqualDeep(@as([]const sr.StoreRequest, &.{.{ .role = "bun_packages", .label = "//:bun-workspace" }}), pack.stores);
    try std.testing.expectEqual(@as(usize, 0), check.stores.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", check_script, "--" }), check.argv);
    try std.testing.expectEqual(@as(usize, 0), check.outputs.len);
    try std.testing.expectEqual(@as(u64, 1), check.input_depset);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "bun", "rule_scripts" }), check.toolchains);
    const spec = out.run_spec.?;
    try std.testing.expectEqual(@as(u64, 2), spec.input_depset);
    try std.testing.expectEqual(@as(usize, 0), spec.toolchains.len);
    try std.testing.expectEqualDeep(@as([]const sr.Provider, &.{
        .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 2 } }} },
        .{ .name = "NpmPackageInfo", .fields = &.{
            .{ .key = "tarball", .value = .{ .string = archive } },
            .{ .key = "package_name", .value = .{ .string = "@mimiskelda/result" } },
            .{ .key = "policy", .value = .{ .string = policy_file } },
            .{ .key = "publish_files", .value = .{ .depset = 1 } },
        } },
    }), out.providers);
}

test "running copies the tarball into the workspace and takes no arguments" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const run_script = "set -eu\n" ++
        "SINDRI_OUTPUTS=\"$PWD\"\n" ++
        "cd \"$SINDRI_WORKSPACE_ROOT\"\n" ++
        "if [ \"$#\" -ne 0 ]; then echo \"npm_package takes no arguments after --\" >&2; exit 2; fi\n" ++
        "mkdir -p \"$(dirname '" ++ archive ++ "')\"\n" ++
        "rm -f '" ++ archive ++ "'\n" ++
        "cp \"$SINDRI_OUTPUTS\"/'" ++ archive ++ "' '" ++ archive ++ "'\n" ++
        "'echo' 'npm archive: " ++ archive ++ "'";
    const out = try t.run(@This(), try withResultAttrs(&t, result_pkg));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", run_script, "--" }), out.run_spec.?.entrypoint);
}

test "names the missing attribute, policy dep or policy file" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), result_pkg, "missing required string attribute 'package_name'");
    var no_policy_dep = result_pkg;
    no_policy_dep.deps = result_deps[0..2];
    try t.expectFailure(@This(), try withResultAttrs(&t, no_policy_dep), "deps must include //:npm-package-policy (the npm policy named by 'policy')");
    try t.expectFailure(@This(), try t.withAttrs(result_pkg, &.{.{ "package_name", testing.str("@mimiskelda/result") }}), "missing required attribute 'policy': the label of this workspace's npm policy module, also listed in deps");
    var two_files = result_pkg;
    two_files.depset_files = &.{.{ .key = 9, .value = &.{ policy_file, "policy/other.ts" } }};
    try t.expectFailure(@This(), try withResultAttrs(&t, two_files), "//:npm-package-policy must provide exactly one file (the npm policy module), found 2");
    var no_workspace = result_pkg;
    no_workspace.deps = result_deps[1..];
    try t.expectFailure(@This(), try withResultAttrs(&t, no_workspace), "this target installs Bun packages, but its deps reach no Bun workspace: add the workspace's bun_workspace target (//:bun-workspace at the workspace root) to its deps");
}

test "a policy label starting with a colon names a target in the package" {
    var t = testing.Fixture.init();
    defer t.deinit();
    var local = result_pkg;
    local.deps = &.{ result_deps[0], result_deps[1], filesDep("//libs/ts/result:policy", 9) };
    _ = try t.run(@This(), try t.withAttrs(local, &.{ .{ "package_name", testing.str("@mimiskelda/result") }, .{ "policy", testing.str(":policy") } }));
}
