const std = @import("std");
const root = @import("root.zig");
const action = @import("action.zig");
const attr = @import("attr.zig");
const cmd_mod = @import("cmd.zig");
const target_mod = @import("target.zig");
const store_mod = @import("store.zig");
const Context = root.Context;
const Error = root.Error;
const Input = root.Input;
const Output = root.Output;
const Provider = root.Provider;
const Cmd = cmd_mod.Cmd;
const Step = action.Step;
const ScriptVar = action.ScriptVar;

pub const toolchain = "go";

pub const store_plugin = "go";

pub const store_role = "go_modules";

pub const lock_file_names = [_][]const u8{ "go.sum", "go.work.sum" };

pub const workspace_provider_name = "GoWorkspaceInfo";

pub const pass_through_env = [_][]const u8{ "PATH", "HOME", "TMPDIR", "TERM", "NO_COLOR" };

pub const Workspace = struct { dir: []const u8, work: bool, store: []const u8 };

pub fn workspaceProvider(ctx: *Context, ws: Workspace) Error!Provider {
    return .{ .name = workspace_provider_name, .fields = try ctx.list(root.ProviderField, &.{
        .{ .key = "dir", .value = .{ .string = ws.dir } },
        .{ .key = "work", .value = .{ .boolean = ws.work } },
        .{ .key = "store", .value = .{ .string = ws.store } },
    }) };
}

pub fn lockFiles(ctx: *Context, input: Input) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (input.srcs) |src| {
        const base = std.fs.path.basenamePosix(src);
        for (lock_file_names) |name| if (std.mem.eql(u8, base, name)) try out.append(ctx.arena, src);
    }
    return out.items;
}

pub fn workspaceOfTarget(ctx: *Context, input: Input) Error!Output {
    try attr.reject(ctx, input, "store", "attribute 'store' was removed: go_workspace defines its store from its go.sum and go.work.sum srcs");
    const locks = try lockFiles(ctx, input);
    const ws: Workspace = .{ .dir = input.pkg, .work = root.contains(input.srcs, "go.work"), .store = if (locks.len == 0) "" else input.label };
    var out = try target_mod.sourceGroup(ctx, input);
    out.providers = try ctx.concat(Provider, &.{ out.providers, &.{try workspaceProvider(ctx, ws)} });
    if (locks.len == 0) {
        out.providers = try ctx.concat(Provider, &.{ out.providers, &.{try store_mod.provider(ctx, .{ .label = input.label, .plugin = store_plugin })} });
        return out;
    }
    return store_mod.addDefinition(ctx, out, try store_mod.define(ctx, input, store_plugin, locks));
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

pub fn stores(ctx: *Context, ws: Workspace) Error![]const root.StoreRequest {
    if (ws.store.len == 0) return &.{};
    return ctx.list(root.StoreRequest, &.{.{ .role = store_role, .label = ws.store }});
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
        try vars.append(ctx.arena, .{ .name = "GOMODCACHE", .value = .{ .toolchain = store_role } });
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
    return target_mod.cachedOutput(ctx, input, a, .{
        .entrypoint = try action.render(ctx, run_steps, .workspace),
        .pass_through_env = &pass_through_env,
        .input_depset = 1,
    });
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
    a = try a.toolchains(ctx, &.{toolchain});
    a = try a.stores(ctx, try stores(ctx, ws));
    return a.build(ctx);
}

pub fn goSrcs(ctx: *Context, input: Input) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (try target_mod.srcExecPaths(ctx, input)) |src| if (std.mem.endsWith(u8, src, ".go")) try out.append(ctx.arena, src);
    if (out.items.len == 0) return ctx.fail("attribute 'srcs' must name at least one .go file", .{});
    return out.items;
}

pub fn fixLabel(ctx: *Context, dir: []const u8, name: []const u8) Error![]const u8 {
    return ctx.print("//{s}:{s}", .{ dir, name });
}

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
    const ws: Workspace = .{ .dir = "libs/go", .work = true, .store = "//libs/go:go-workspace" };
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
    const with_store = try action.render(ctx, try envSteps(ctx, .{ .dir = "libs/go", .work = true, .store = "//libs/go:go-workspace" }, .sandbox), .sandbox);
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
}

test "a Go action runs the go toolchain and requests the workspace's store as go_modules" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const step: Step = .{ .run = try goCmd(ctx, .{ .dir = "", .work = false, .store = "" }, "vet") };
    const stored = try goAction(ctx, .{ .dir = "", .work = false, .store = "//:go-workspace" }, &.{step});
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"go"}), stored.toolchains);
    try std.testing.expectEqualDeep(@as([]const root.StoreRequest, &.{.{ .role = "go_modules", .label = "//:go-workspace" }}), stored.stores);
    try std.testing.expect(std.mem.indexOf(u8, stored.argv[2], "\nGOMODCACHE=\"$SINDRI_TOOLCHAIN_GO_MODULES\"\n") != null);
    const bare = try goAction(ctx, .{ .dir = "", .work = false, .store = "" }, &.{step});
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"go"}), bare.toolchains);
    try std.testing.expectEqual(@as(usize, 0), bare.stores.len);
    try std.testing.expect(std.mem.indexOf(u8, bare.argv[2], "export GOMODCACHE=\"$GO_TMP/modcache\"") != null);
}
