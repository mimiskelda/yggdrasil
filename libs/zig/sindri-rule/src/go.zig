const std = @import("std");
const root = @import("root.zig");
const action = @import("action.zig");
const attr = @import("attr.zig");
const cmd_mod = @import("cmd.zig");
const target_mod = @import("target.zig");
const Context = root.Context;
const Error = root.Error;
const Input = root.Input;
const Output = root.Output;
const Provider = root.Provider;
const Cmd = cmd_mod.Cmd;
const Arg = cmd_mod.Arg;
const Step = action.Step;
const ScriptVar = action.ScriptVar;

pub const toolchain = "go";

pub const workspace_provider_name = "GoWorkspaceInfo";

pub const map_file = "sindri-go-deps.json";

pub const default_platforms = [_][]const u8{ "darwin/amd64", "darwin/arm64", "linux/amd64", "linux/arm64", "windows/amd64" };

pub const generator_source = @embedFile("go_deps/main.go");

pub const pass_through_env = [_][]const u8{ "PATH", "HOME", "TMPDIR", "TERM", "NO_COLOR" };

pub const Workspace = struct { dir: []const u8, work: bool, store: []const u8 };

pub fn workspaceProvider(ctx: *Context, ws: Workspace) Error!Provider {
    return .{ .name = workspace_provider_name, .fields = try ctx.list(root.ProviderField, &.{
        .{ .key = "dir", .value = .{ .string = ws.dir } },
        .{ .key = "work", .value = .{ .boolean = ws.work } },
        .{ .key = "store", .value = .{ .string = ws.store } },
    }) };
}

pub fn workspaceOfTarget(ctx: *Context, input: Input) Error!Workspace {
    const store = if (attr.get(input, "store") == null) "" else attr.string(input, "store") orelse return ctx.fail("attribute 'store' must be a string", .{});
    for (store) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return ctx.fail("attribute 'store' must name a WORKSPACE.kdl store (letters, digits and '_'), got '{s}'", .{store});
    return .{ .dir = input.pkg, .work = root.contains(input.srcs, "go.work"), .store = store };
}

pub fn workspace(ctx: *Context, input: Input) Error!Workspace {
    var found: ?Workspace = null;
    var found_label: []const u8 = "";
    for (input.deps) |dep| {
        const p = target_mod.provider(dep, workspace_provider_name) orelse continue;
        const ws = decodeWorkspace(p) orelse return ctx.fail("dep {s} has a malformed {s} provider", .{ dep.label, workspace_provider_name });
        if (found != null) return ctx.fail("more than one dep provides {s}: {s} and {s}", .{ workspace_provider_name, found_label, dep.label });
        found = ws;
        found_label = dep.label;
    }
    return found orelse ctx.fail("no dep provides {s}: add //<R>:go-workspace to this target's deps, where <R> is the directory of the go.work or go.mod of this package's Go workspace", .{workspace_provider_name});
}

pub fn packagePattern(ctx: *Context, input: Input, ws: Workspace) Error![]const u8 {
    if (std.mem.eql(u8, input.pkg, ws.dir)) return ".";
    if (ws.dir.len == 0) return ctx.print("./{s}", .{input.pkg});
    if (input.pkg.len > ws.dir.len and std.mem.startsWith(u8, input.pkg, ws.dir) and input.pkg[ws.dir.len] == '/') return ctx.print("./{s}", .{input.pkg[ws.dir.len + 1 ..]});
    return ctx.fail("package '{s}' is outside the Go workspace at {s}", .{ input.pkg, try describeRoot(ctx, ws.dir) });
}

pub fn toolchains(ctx: *Context, ws: Workspace) Error![]const []const u8 {
    if (ws.store.len == 0) return ctx.list([]const u8, &.{toolchain});
    return ctx.list([]const u8, &.{ toolchain, ws.store });
}

pub fn goCmd(ctx: *Context, ws: Workspace, subcommand: []const u8) Error!Cmd {
    return (try Cmd.init("go").arg(ctx, subcommand)).inDir(ws.dir);
}

pub fn envSteps(ctx: *Context, ws: Workspace, place: action.Place) Error![]const Step {
    const tmp: Step = switch (place) {
        .sandbox => .{ .scratch = &.{ "HOME", "GO_TMP" } },
        .workspace => .{ .temp_dir = "GO_TMP" },
    };
    var vars: std.ArrayList(ScriptVar) = .empty;
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.append(ctx.arena, "export GOPROXY=off GOSUMDB=off GOFLAGS=-mod=readonly GOTOOLCHAIN=local GOENV=off CGO_ENABLED=0 GOCACHE=\"$GO_TMP/cache\" GOPATH=\"$GO_TMP/path\"");
    if (ws.store.len == 0) {
        try lines.append(ctx.arena, "export GOMODCACHE=\"$GO_TMP/modcache\"");
    } else {
        try vars.append(ctx.arena, .{ .name = "GOMODCACHE", .value = .{ .toolchain = ws.store } });
        try lines.appendSlice(ctx.arena, &.{ "case \"$GOMODCACHE\" in /*) ;; *) GOMODCACHE=\"$PWD/$GOMODCACHE\" ;; esac", "export GOMODCACHE" });
    }
    if (ws.work) {
        try vars.append(ctx.arena, .{ .name = "GOWORK", .value = .{ .lit = try joinPath(ctx, ws.dir, "go.work") } });
        try lines.append(ctx.arena, "export GOWORK=\"$PWD/$GOWORK\"");
    } else {
        try lines.append(ctx.arena, "export GOWORK=off");
    }
    return ctx.list(Step, &.{ tmp, .{ .script = .{ .lines = lines.items, .vars = vars.items } } });
}

pub fn cachedOutput(ctx: *Context, input: Input, a: root.Action) Error!Output {
    return cachedOutputWith(ctx, input, a, &.{});
}

pub fn cachedOutputWith(ctx: *Context, input: Input, a: root.Action, run_steps: []const Step) Error!Output {
    return .{
        .depsets = try ctx.list(root.DepsetDecl, &.{ try target_mod.inputsDepset(ctx, input), .{ .generated = a.outputs } }),
        .actions = try ctx.list(root.Action, &.{a}),
        .run_spec = .{
            .entrypoint = try action.render(ctx, run_steps, .workspace),
            .pass_through_env = &pass_through_env,
            .input_depset = 1,
        },
        .providers = try ctx.list(Provider, &.{try target_mod.defaultInfo(ctx, 1)}),
    };
}

pub fn cachedAction(ctx: *Context, input: Input, ws: Workspace, steps: []const Step) Error!Output {
    return cachedOutput(ctx, input, try goAction(ctx, ws, steps));
}

pub fn cachedActionCopied(ctx: *Context, input: Input, ws: Workspace, steps: []const Step) Error!Output {
    const a = try goAction(ctx, ws, steps);
    return cachedOutputWith(ctx, input, a, try ctx.list(Step, &.{.{ .copy_to_workspace = a.outputs }}));
}

fn goAction(ctx: *Context, ws: Workspace, steps: []const Step) Error!root.Action {
    var a = try action.Action.init(0).steps(ctx, try envSteps(ctx, ws, .sandbox));
    a = try a.steps(ctx, steps);
    a = try a.toolchains(ctx, try toolchains(ctx, ws));
    return a.build(ctx);
}

pub fn platforms(ctx: *Context, input: Input) Error![]const []const u8 {
    if (attr.get(input, "platforms") == null) return &default_platforms;
    const list = try attr.optionalStringList(ctx, input, "platforms");
    if (list.len == 0) return ctx.fail("attribute 'platforms' must name at least one GOOS/GOARCH pair", .{});
    for (list) |p| {
        const slash = std.mem.indexOfScalar(u8, p, '/') orelse return ctx.fail("attribute 'platforms': '{s}' is not GOOS/GOARCH", .{p});
        const valid = slash > 0 and slash + 1 < p.len and std.mem.indexOfScalar(u8, p[slash + 1 ..], '/') == null and std.mem.indexOfAny(u8, p, ", \t") == null;
        if (!valid) return ctx.fail("attribute 'platforms': '{s}' is not GOOS/GOARCH", .{p});
    }
    return list;
}

pub fn goSrcs(ctx: *Context, input: Input) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (try target_mod.srcExecPaths(ctx, input)) |src| if (std.mem.endsWith(u8, src, ".go")) try out.append(ctx.arena, src);
    if (out.items.len == 0) return ctx.fail("attribute 'srcs' must name at least one .go file", .{});
    return out.items;
}

pub fn mapPath(ctx: *Context, ws: Workspace) Error![]const u8 {
    return joinPath(ctx, ws.dir, map_file);
}

pub fn fixLabel(ctx: *Context, dir: []const u8, name: []const u8) Error![]const u8 {
    return ctx.print("//{s}:{s}", .{ dir, name });
}

pub const GeneratorMode = enum { write, check };

pub fn generatorSteps(ctx: *Context, ws: Workspace, mode: GeneratorMode, platform_list: []const []const u8) Error![]const Step {
    const flag = switch (mode) {
        .write => "-write",
        .check => "-check",
    };
    const map: cmd_mod.Value = switch (mode) {
        .write => .{ .out = try mapPath(ctx, ws) },
        .check => .{ .lit = map_file },
    };
    const run = (try Cmd.init("sindri_go_deps").args(ctx, &.{
        Arg.optOf(flag, map),
        Arg.optOf("-platforms", .{ .lit = try std.mem.join(ctx.arena, ",", platform_list) }),
    })).inDir(ws.dir);
    const build: Step = .{ .script = .{ .lines = &build_generator } };
    return switch (mode) {
        .write => ctx.list(Step, &.{ build, .{ .run = run } }),
        .check => ctx.list(Step, &.{ build, .{ .script = .{
            .lines = try ctx.concat([]const u8, &.{ &.{ "sindri_status=0", try ctx.print("{s} || sindri_status=$?", .{try run.shellLine(ctx)}) }, &stale_lines }),
            .vars = try ctx.list(ScriptVar, &.{
                .{ .name = "MAP", .value = .{ .lit = try mapPath(ctx, ws) } },
                .{ .name = "FIX", .value = .{ .lit = try fixLabel(ctx, ws.dir, "go-deps") } },
            }),
        } } }),
    };
}

const stale_lines = [_][]const u8{
    "if [ \"$sindri_status\" -eq 3 ]; then printf '%s is stale; run ./sindri run %s and commit it\\n' \"$MAP\" \"$FIX\" >&2; fi",
    "exit \"$sindri_status\"",
};

const heredoc_end = "SINDRI_GO_DEPS_EOF";

const build_generator = blk: {
    const source = action.scriptLines(generator_source);
    const head = [_][]const u8{
        "mkdir -p \"$GO_TMP/gen\"",
        "cat >\"$GO_TMP/gen/main.go\" <<'" ++ heredoc_end ++ "'",
    };
    const tail = [_][]const u8{
        heredoc_end,
        "printf 'module sindrigodeps\\n\\ngo 1.24\\n' >\"$GO_TMP/gen/go.mod\"",
        "(cd \"$GO_TMP/gen\" && GOWORK=off go build -o \"$GO_TMP/sindri-go-deps\" .)",
        "sindri_go_deps() { \"$GO_TMP/sindri-go-deps\" \"$@\"; }",
    };
    const body = if (source.len > 0 and source[source.len - 1].len == 0) source[0 .. source.len - 1] else source;
    var out: [head.len + body.len + tail.len][]const u8 = undefined;
    for (head, 0..) |l, i| out[i] = l;
    for (body, 0..) |l, i| out[head.len + i] = l;
    for (tail, 0..) |l, i| out[head.len + body.len + i] = l;
    const final = out;
    break :blk final;
};

fn joinPath(ctx: *Context, dir: []const u8, name: []const u8) Error![]const u8 {
    if (dir.len == 0) return name;
    return ctx.print("{s}/{s}", .{ dir, name });
}

fn describeRoot(ctx: *Context, dir: []const u8) Error![]const u8 {
    if (dir.len == 0) return "the root";
    return ctx.print("{s}", .{dir});
}

fn decodeWorkspace(p: Provider) ?Workspace {
    const dir = target_mod.providerField(p, "dir") orelse return null;
    const work = target_mod.providerField(p, "work") orelse return null;
    const store = target_mod.providerField(p, "store") orelse return null;
    if (dir != .string or work != .boolean or store != .string) return null;
    return .{ .dir = dir.string, .work = work.boolean, .store = store.string };
}

const testing = @import("testing.zig");

pub fn workspaceDep(ctx: *Context, label: []const u8, ws: Workspace) Error!root.Dep {
    return .{ .label = label, .providers = try ctx.list(Provider, &.{ try target_mod.defaultInfo(ctx, 9), try workspaceProvider(ctx, ws) }) };
}

test "the workspace comes from the one direct dep that provides it" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const ws: Workspace = .{ .dir = "libs/go", .work = true, .store = "go_modules" };
    const dep = try workspaceDep(ctx, "//libs/go:go-workspace", ws);
    try std.testing.expectEqualDeep(ws, try workspace(ctx, .{ .deps = &.{ .{ .label = "//x:y" }, dep } }));
    try std.testing.expectError(error.RuleFailed, workspace(ctx, .{ .deps = &.{.{ .label = "//x:y" }} }));
    try std.testing.expect(std.mem.startsWith(u8, ctx.message, "no dep provides GoWorkspaceInfo: add //<R>:go-workspace"));
    try std.testing.expectError(error.RuleFailed, workspace(ctx, .{ .deps = &.{ dep, try workspaceDep(ctx, "//:go-workspace", .{ .dir = "", .work = false, .store = "" }) } }));
    try std.testing.expectEqualStrings("more than one dep provides GoWorkspaceInfo: //libs/go:go-workspace and //:go-workspace", ctx.message);
    const bad: root.Dep = .{ .label = "//bad:go-workspace", .providers = &.{.{ .name = workspace_provider_name, .fields = &.{.{ .key = "dir", .value = .{ .integer = 1 } }} }} };
    try std.testing.expectError(error.RuleFailed, workspace(ctx, .{ .deps = &.{bad} }));
    try std.testing.expectEqualStrings("dep //bad:go-workspace has a malformed GoWorkspaceInfo provider", ctx.message);
}

test "a package's pattern is relative to the workspace root, which must contain it" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const nested: Workspace = .{ .dir = "libs/go", .work = false, .store = "" };
    const at_root: Workspace = .{ .dir = "", .work = false, .store = "" };
    try std.testing.expectEqualStrings(".", try packagePattern(ctx, .{ .pkg = "libs/go" }, nested));
    try std.testing.expectEqualStrings("./a/b", try packagePattern(ctx, .{ .pkg = "libs/go/a/b" }, nested));
    try std.testing.expectEqualStrings(".", try packagePattern(ctx, .{ .pkg = "" }, at_root));
    try std.testing.expectEqualStrings("./apps/x", try packagePattern(ctx, .{ .pkg = "apps/x" }, at_root));
    try std.testing.expectError(error.RuleFailed, packagePattern(ctx, .{ .pkg = "libs/gox" }, nested));
    try std.testing.expectEqualStrings("package 'libs/gox' is outside the Go workspace at libs/go", ctx.message);
    try std.testing.expectError(error.RuleFailed, packagePattern(ctx, .{ .pkg = "" }, nested));
}

test "the environment points Go at the store and the go.work, offline" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const with_store = try action.render(ctx, try envSteps(ctx, .{ .dir = "libs/go", .work = true, .store = "go_modules" }, .sandbox), .sandbox);
    try std.testing.expectEqualStrings(
        \\set -eu
        \\export TMPDIR=/tmp HOME="$PWD/.sindri-home" GO_TMP="$PWD/.sindri-go-tmp"
        \\mkdir -p "$HOME" "$GO_TMP"
        \\GOMODCACHE="$SINDRI_TOOLCHAIN_GO_MODULES"
        \\GOWORK='libs/go/go.work'
        \\export GOPROXY=off GOSUMDB=off GOFLAGS=-mod=readonly GOTOOLCHAIN=local GOENV=off CGO_ENABLED=0 GOCACHE="$GO_TMP/cache" GOPATH="$GO_TMP/path"
        \\case "$GOMODCACHE" in /*) ;; *) GOMODCACHE="$PWD/$GOMODCACHE" ;; esac
        \\export GOMODCACHE
        \\export GOWORK="$PWD/$GOWORK"
    , with_store[2]);
    const bare = try action.render(ctx, try envSteps(ctx, .{ .dir = "", .work = false, .store = "" }, .workspace), .workspace);
    try std.testing.expectEqualStrings(
        \\set -eu
        \\cd "$SINDRI_WORKSPACE_ROOT"
        \\GO_TMP="$(mktemp -d "${TMPDIR:-/tmp}/sindri.XXXXXX")"
        \\trap 'rm -rf "$GO_TMP"' EXIT
        \\export GOPROXY=off GOSUMDB=off GOFLAGS=-mod=readonly GOTOOLCHAIN=local GOENV=off CGO_ENABLED=0 GOCACHE="$GO_TMP/cache" GOPATH="$GO_TMP/path"
        \\export GOMODCACHE="$GO_TMP/modcache"
        \\export GOWORK=off
    , bare[2]);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "go", "go_modules" }), try toolchains(ctx, .{ .dir = "", .work = false, .store = "go_modules" }));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"go"}), try toolchains(ctx, .{ .dir = "", .work = false, .store = "" }));
}

test "the generator is written from its embedded source and run from the workspace root" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const ws: Workspace = .{ .dir = "libs/go", .work = false, .store = "" };
    const steps = try generatorSteps(ctx, ws, .write, &.{ "linux/amd64", "darwin/arm64" });
    const lines = steps[0].script.lines;
    try std.testing.expectEqualStrings("cat >\"$GO_TMP/gen/main.go\" <<'SINDRI_GO_DEPS_EOF'", lines[1]);
    try std.testing.expectEqualStrings("package main", lines[2]);
    try std.testing.expect(std.mem.indexOf(u8, generator_source, "\n" ++ heredoc_end ++ "\n") == null);
    try std.testing.expectEqualStrings(heredoc_end, lines[lines.len - 4]);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "sindri_go_deps", "-write", "sindri-go-deps.json", "-platforms", "linux/amd64,darwin/arm64" }), try steps[1].run.render(ctx));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"libs/go/sindri-go-deps.json"}), try action.outputs(ctx, steps));
    try std.testing.expectEqualStrings("libs/go", steps[1].run.dir);
    const check = try generatorSteps(ctx, .{ .dir = "", .work = false, .store = "" }, .check, &default_platforms);
    try std.testing.expectEqualDeep(@as([]const ScriptVar, &.{ .{ .name = "MAP", .value = .{ .lit = "sindri-go-deps.json" } }, .{ .name = "FIX", .value = .{ .lit = "//:go-deps" } } }), check[1].script.vars);
    try std.testing.expectEqualStrings("'sindri_go_deps' '-check' 'sindri-go-deps.json' '-platforms' 'darwin/amd64,darwin/arm64,linux/amd64,linux/arm64,windows/amd64' || sindri_status=$?", check[1].script.lines[1]);
}

test "platforms default to the five release platforms and must be GOOS/GOARCH" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try std.testing.expectEqualDeep(@as([]const []const u8, &default_platforms), try platforms(ctx, .{}));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"linux/amd64"}), try platforms(ctx, try t.withAttrs(.{}, &.{.{ "platforms", testing.str("linux/amd64") }})));
    for ([_][]const u8{ "linux", "/amd64", "linux/", "a/b/c", "linux/amd64,darwin/arm64" }) |bad| {
        try std.testing.expectError(error.RuleFailed, platforms(ctx, try t.withAttrs(.{}, &.{.{ "platforms", testing.str(bad) }})));
    }
    try std.testing.expectError(error.RuleFailed, platforms(ctx, try t.withAttrs(.{}, &.{.{ "platforms", try t.strs(&.{}) }})));
}
