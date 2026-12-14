const std = @import("std");
const root = @import("root.zig");
const action = @import("action.zig");
const attr = @import("attr.zig");
const cmd_mod = @import("cmd.zig");
const target_mod = @import("target.zig");
const go = @import("go.zig");
const Context = root.Context;
const Error = root.Error;
const Input = root.Input;
const Output = root.Output;
const Provider = root.Provider;
const ProviderField = root.ProviderField;
const DepsetDecl = root.DepsetDecl;
const Cmd = cmd_mod.Cmd;
const Arg = cmd_mod.Arg;
const Step = action.Step;
const ScriptVar = action.ScriptVar;

pub const tools_provider_name = "GoToolsInfo";
pub const third_party_provider_name = "GoThirdPartyInfo";
pub const package_provider_name = "GoPackageInfo";
pub const import_provider_name = "GoImportInfo";

pub const std_archive_chunks = 4;

pub const test_timeout = "10m0s";

const builder_program = "go-builder";

const builder_sources = [_]struct { []const u8, []const u8 }{
    .{ "go.mod", @embedFile("go_builder/go.mod") },
    .{ "main.go", @embedFile("go_builder/main.go") },
    .{ "archive.go", @embedFile("go_builder/archive.go") },
    .{ "compile.go", @embedFile("go_builder/compile.go") },
    .{ "modinfo.go", @embedFile("go_builder/modinfo.go") },
    .{ "stdlib.go", @embedFile("go_builder/stdlib.go") },
    .{ "testmain.go", @embedFile("go_builder/testmain.go") },
    .{ "thirdparty.go", @embedFile("go_builder/thirdparty.go") },
    .{ "vetx.go", @embedFile("go_builder/vetx.go") },
};

const heredoc_end = "SINDRI_GO_BUILDER_EOF";

const build_builder_lines = blk: {
    var lines: []const []const u8 = &.{ "GO_BUILDER_SRC=\"$GO_TMP/go-builder-src\"", "mkdir -p \"$GO_BUILDER_SRC\"" };
    for (builder_sources) |f| {
        lines = lines ++ [_][]const u8{"cat >\"$GO_BUILDER_SRC/" ++ f[0] ++ "\" <<'" ++ heredoc_end ++ "'"};
        const body = if (std.mem.endsWith(u8, f[1], "\n")) f[1][0 .. f[1].len - 1] else f[1];
        lines = lines ++ action.scriptLines(body);
        lines = lines ++ [_][]const u8{heredoc_end};
    }
    lines = lines ++ [_][]const u8{
        "mkdir -p \"$(dirname \"$GO_BUILDER_OUT\")\"",
        "GO_BUILDER_OUT=\"$PWD/$GO_BUILDER_OUT\"",
        "(cd \"$GO_BUILDER_SRC\" && GOWORK=off go build -trimpath -o \"$GO_BUILDER_OUT\" .)",
    };
    const final = lines[0..lines.len].*;
    break :blk final;
};

pub const Tools = struct {
    builder: u64,
    modinfo: u64,
    std_x: u64,
    std_a: u64,
    std_vetx: u64,
    third_party_dir: []const u8,
};

pub const Package = struct {
    x: u64,
    vetx: u64,
    xs: u64,
    link: u64,
    srcs: u64,
    ext: u64,
};

pub const ThirdParty = struct { path: []const u8, x: u64, a: u64, vetx: u64 };

pub const Paths = struct {
    builder: []const u8,
    modinfo: []const u8,
    std_x: []const u8,
    std_a: [std_archive_chunks][]const u8,
    std_vetx: []const u8,
    third_party_dir: []const u8,

    pub fn of(ctx: *Context, input: Input) Error!Paths {
        const base = try target_mod.qualify(ctx, input, input.name);
        var std_a: [std_archive_chunks][]const u8 = undefined;
        for (&std_a, 0..) |*p, i| p.* = try ctx.print("{s}.std.a{d}.tar", .{ base, i });
        return .{
            .builder = try ctx.print("{s}.go-builder", .{base}),
            .modinfo = try ctx.print("{s}.modinfo", .{base}),
            .std_x = try ctx.print("{s}.std.x.tar", .{base}),
            .std_a = std_a,
            .std_vetx = try ctx.print("{s}.std.vetx.tar", .{base}),
            .third_party_dir = try ctx.print("{s}.third_party", .{base}),
        };
    }

    pub fn thirdPartyX(self: Paths, ctx: *Context, path: []const u8) Error![]const u8 {
        return ctx.print("{s}/{s}.x", .{ self.third_party_dir, path });
    }

    pub fn thirdPartyA(self: Paths, ctx: *Context, path: []const u8) Error![]const u8 {
        return ctx.print("{s}/{s}.a.tar", .{ self.third_party_dir, path });
    }

    pub fn thirdPartyVetx(self: Paths, ctx: *Context, path: []const u8) Error![]const u8 {
        return ctx.print("{s}/{s}.vetx", .{ self.third_party_dir, path });
    }
};

const DepsetList = struct {
    items: std.ArrayList(DepsetDecl) = .empty,

    fn add(self: *DepsetList, ctx: *Context, d: DepsetDecl) Error!u64 {
        try self.items.append(ctx.arena, d);
        return self.items.items.len - 1;
    }
};

fn plainWorkspace(ws: go.Workspace) go.Workspace {
    return .{ .dir = ws.dir, .work = false, .store = "" };
}

fn srcIdsWhere(ctx: *Context, input: Input, comptime keep: fn ([]const u8) bool) Error![]const u64 {
    var out: std.ArrayList(u64) = .empty;
    for (input.srcs, 0..) |src, i| {
        if (i < input.src_artifact_ids.len and keep(src)) try out.append(ctx.arena, input.src_artifact_ids[i]);
    }
    return out.items;
}

fn isModFile(path: []const u8) bool {
    const base = std.fs.path.basenamePosix(path);
    return std.mem.eql(u8, base, "go.mod") or std.mem.eql(u8, base, "go.work");
}

fn useBuilder(ctx: *Context, builder: []const u8) Error!Step {
    return .{ .script = .{
        .lines = &.{
            "mkdir -p .sindri-go-bin",
            "cp \"$GO_BUILDER\" .sindri-go-bin/" ++ builder_program,
            "PATH=\"$PWD/.sindri-go-bin:$PATH\"",
            "export PATH",
        },
        .vars = try ctx.list(ScriptVar, &.{.{ .name = "GO_BUILDER", .value = .{ .in = builder } }}),
    } };
}

fn goActionOf(ctx: *Context, input_depset: u64, ws: go.Workspace, steps: []const Step, extra_outputs: []const []const u8) Error!root.Action {
    var a = try action.Action.init(input_depset).steps(ctx, try go.envSteps(ctx, ws, .sandbox));
    a = try a.steps(ctx, steps);
    a = try a.toolchains(ctx, &.{go.toolchain});
    a = try a.stores(ctx, try go.stores(ctx, ws));
    if (extra_outputs.len > 0) a = try a.extraOutputs(ctx, extra_outputs);
    var built = try a.build(ctx);
    built.exec = .target;
    return built;
}

pub fn thirdPartyImports(ctx: *Context, input: Input) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (input.deps) |dep| {
        const p = target_mod.provider(dep, import_provider_name) orelse continue;
        const path = target_mod.providerField(p, "path") orelse return ctx.fail("dep {s} has a malformed {s} provider", .{ dep.label, import_provider_name });
        if (path != .string or path.string.len == 0) return ctx.fail("dep {s} has a malformed {s} provider", .{ dep.label, import_provider_name });
        if (!root.contains(out.items, path.string)) try out.append(ctx.arena, path.string);
    }
    std.mem.sort([]const u8, out.items, {}, lessThan);
    return out.items;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

pub fn workspaceOutput(ctx: *Context, input: Input) Error!Output {
    var out = try go.workspaceOfTarget(ctx, input);
    const ws = go.Workspace{ .dir = input.pkg, .work = root.contains(input.srcs, "go.work"), .store = if ((try go.lockFiles(ctx, input)).len == 0) "" else input.label };
    const imports = try thirdPartyImports(ctx, input);
    if (imports.len > 0 and ws.store.len == 0) return ctx.fail("third-party imports need a store, but no go.sum or go.work.sum is among srcs: {s}", .{imports[0]});
    const paths = try Paths.of(ctx, input);
    var d: DepsetList = .{};
    try d.items.appendSlice(ctx.arena, out.depsets);
    const builder_d = try d.add(ctx, .{ .generated = try ctx.list([]const u8, &.{paths.builder}) });
    const modinfo_d = try d.add(ctx, .{ .generated = try ctx.list([]const u8, &.{paths.modinfo}) });
    const std_x_d = try d.add(ctx, .{ .generated = try ctx.list([]const u8, &.{paths.std_x}) });
    const std_a_d = try d.add(ctx, .{ .generated = try ctx.list([]const u8, &paths.std_a) });
    const std_vetx_d = try d.add(ctx, .{ .generated = try ctx.list([]const u8, &.{paths.std_vetx}) });
    const builder_in = try d.add(ctx, .{});
    const modinfo_in = try d.add(ctx, .{ .direct = try srcIdsWhere(ctx, input, isModFile), .generated = try ctx.list([]const u8, &.{paths.builder}) });
    const std_in = try d.add(ctx, .{ .generated = try ctx.list([]const u8, &.{paths.builder}) });

    const plain = plainWorkspace(ws);
    var actions: std.ArrayList(root.Action) = .empty;
    try actions.append(ctx.arena, try goActionOf(ctx, builder_in, plain, &.{.{ .script = .{
        .lines = &build_builder_lines,
        .vars = try ctx.list(ScriptVar, &.{.{ .name = "GO_BUILDER_OUT", .value = .{ .out = paths.builder } }}),
    } }}, &.{}));

    var mod_args: std.ArrayList(Arg) = .empty;
    try mod_args.append(ctx.arena, Arg.optOf("-o", .{ .out = paths.modinfo }));
    for (try target_mod.srcExecPaths(ctx, input)) |src| {
        if (std.mem.eql(u8, std.fs.path.basenamePosix(src), "go.work")) try mod_args.append(ctx.arena, Arg.optOf("-work", .{ .in = src }));
    }
    for (try target_mod.srcExecPaths(ctx, input)) |src| {
        if (std.mem.eql(u8, std.fs.path.basenamePosix(src), "go.mod")) try mod_args.append(ctx.arena, .{ .in = src });
    }
    try actions.append(ctx.arena, try goActionOf(ctx, modinfo_in, plain, &.{ try useBuilder(ctx, paths.builder), .{ .run = try (try Cmd.init(builder_program).arg(ctx, "modinfo")).args(ctx, mod_args.items) } }, &.{}));

    var std_args: std.ArrayList(Arg) = .empty;
    try std_args.append(ctx.arena, Arg.optOf("-std-x", .{ .out = paths.std_x }));
    for (paths.std_a) |p| try std_args.append(ctx.arena, Arg.optOf("-std-a", .{ .out = p }));
    try std_args.append(ctx.arena, Arg.optOf("-std-vetx", .{ .out = paths.std_vetx }));
    try actions.append(ctx.arena, try goActionOf(ctx, std_in, plain, &.{ try useBuilder(ctx, paths.builder), .{ .run = try (try Cmd.init(builder_program).arg(ctx, "stdlib")).args(ctx, std_args.items) } }, &.{}));

    var fields: std.ArrayList(ProviderField) = .empty;
    if (imports.len > 0) {
        const tp_in = try d.add(ctx, .{ .direct = input.src_artifact_ids, .generated = try ctx.list([]const u8, &.{ paths.builder, paths.std_x, paths.std_vetx }) });
        var outs: std.ArrayList([]const u8) = .empty;
        var tp_args: std.ArrayList(Arg) = .empty;
        try tp_args.appendSlice(ctx.arena, &.{ Arg.optOf("-std-x", .{ .in = paths.std_x }), Arg.optOf("-std-vetx", .{ .in = paths.std_vetx }), Arg.optOf("-o", .{ .lit = try ctx.print("{s}.third_party", .{input.name}) }) });
        for (imports) |imp| {
            const x = try paths.thirdPartyX(ctx, imp);
            const a = try paths.thirdPartyA(ctx, imp);
            const vetx = try paths.thirdPartyVetx(ctx, imp);
            try outs.appendSlice(ctx.arena, &.{ x, a, vetx });
            try tp_args.append(ctx.arena, .{ .lit = imp });
            const x_d = try d.add(ctx, .{ .generated = try ctx.list([]const u8, &.{x}) });
            const a_d = try d.add(ctx, .{ .generated = try ctx.list([]const u8, &.{a}) });
            const vetx_d = try d.add(ctx, .{ .generated = try ctx.list([]const u8, &.{vetx}) });
            try fields.append(ctx.arena, .{ .key = try ctx.print("x:{s}", .{imp}), .value = .{ .depset = x_d } });
            try fields.append(ctx.arena, .{ .key = try ctx.print("a:{s}", .{imp}), .value = .{ .depset = a_d } });
            try fields.append(ctx.arena, .{ .key = try ctx.print("vetx:{s}", .{imp}), .value = .{ .depset = vetx_d } });
        }
        const run = (try Cmd.init(builder_program).arg(ctx, "thirdparty")).args(ctx, tp_args.items);
        try actions.append(ctx.arena, try goActionOf(ctx, tp_in, ws, &.{ try useBuilder(ctx, paths.builder), .{ .run = (try run).inDir(ws.dir) } }, outs.items));
    }

    out.depsets = d.items.items;
    out.actions = actions.items;
    out.providers = try ctx.concat(Provider, &.{ out.providers, &.{
        try toolsProvider(ctx, .{ .builder = builder_d, .modinfo = modinfo_d, .std_x = std_x_d, .std_a = std_a_d, .std_vetx = std_vetx_d, .third_party_dir = paths.third_party_dir }),
        .{ .name = third_party_provider_name, .fields = fields.items },
    } });
    return out;
}

pub fn toolsProvider(ctx: *Context, t: Tools) Error!Provider {
    return .{ .name = tools_provider_name, .fields = try ctx.list(ProviderField, &.{
        .{ .key = "builder", .value = .{ .depset = t.builder } },
        .{ .key = "modinfo", .value = .{ .depset = t.modinfo } },
        .{ .key = "std_x", .value = .{ .depset = t.std_x } },
        .{ .key = "std_a", .value = .{ .depset = t.std_a } },
        .{ .key = "std_vetx", .value = .{ .depset = t.std_vetx } },
        .{ .key = "third_party_dir", .value = .{ .string = t.third_party_dir } },
    }) };
}

pub fn packageProvider(ctx: *Context, p: Package) Error!Provider {
    return .{ .name = package_provider_name, .fields = try ctx.list(ProviderField, &.{
        .{ .key = "x", .value = .{ .depset = p.x } },
        .{ .key = "vetx", .value = .{ .depset = p.vetx } },
        .{ .key = "xs", .value = .{ .depset = p.xs } },
        .{ .key = "link", .value = .{ .depset = p.link } },
        .{ .key = "srcs", .value = .{ .depset = p.srcs } },
        .{ .key = "ext", .value = .{ .depset = p.ext } },
    }) };
}

pub fn importProvider(ctx: *Context, path: []const u8) Error!Provider {
    return .{ .name = import_provider_name, .fields = try ctx.list(ProviderField, &.{.{ .key = "path", .value = .{ .string = path } }}) };
}

fn depsetField(p: Provider, key: []const u8) ?u64 {
    const v = target_mod.providerField(p, key) orelse return null;
    return if (v == .depset) v.depset else null;
}

fn decodeTools(p: Provider) ?Tools {
    const dir = target_mod.providerField(p, "third_party_dir") orelse return null;
    if (dir != .string) return null;
    return .{
        .builder = depsetField(p, "builder") orelse return null,
        .modinfo = depsetField(p, "modinfo") orelse return null,
        .std_x = depsetField(p, "std_x") orelse return null,
        .std_a = depsetField(p, "std_a") orelse return null,
        .std_vetx = depsetField(p, "std_vetx") orelse return null,
        .third_party_dir = dir.string,
    };
}

fn decodePackage(p: Provider) ?Package {
    return .{
        .x = depsetField(p, "x") orelse return null,
        .vetx = depsetField(p, "vetx") orelse return null,
        .xs = depsetField(p, "xs") orelse return null,
        .link = depsetField(p, "link") orelse return null,
        .srcs = depsetField(p, "srcs") orelse return null,
        .ext = depsetField(p, "ext") orelse return null,
    };
}

pub const Deps = struct {
    ws: go.Workspace,
    tools: Tools,
    packages: []const Package,
    third_party: []const ThirdParty,
};

pub fn deps(ctx: *Context, input: Input) Error!Deps {
    const ws = try go.workspace(ctx, input);
    var tools: ?Tools = null;
    var tp_provider: ?Provider = null;
    var packages: std.ArrayList(Package) = .empty;
    for (input.deps) |dep| {
        if (target_mod.provider(dep, go.workspace_provider_name) != null) {
            const p = target_mod.provider(dep, tools_provider_name) orelse return ctx.fail("dep {s} provides {s} but not {s}: it was built by older Go rules", .{ dep.label, go.workspace_provider_name, tools_provider_name });
            tools = decodeTools(p) orelse return ctx.fail("dep {s} has a malformed {s} provider", .{ dep.label, tools_provider_name });
            tp_provider = target_mod.provider(dep, third_party_provider_name);
        }
        if (target_mod.provider(dep, package_provider_name)) |p| {
            try packages.append(ctx.arena, decodePackage(p) orelse return ctx.fail("dep {s} has a malformed {s} provider", .{ dep.label, package_provider_name }));
        }
    }
    var third: std.ArrayList(ThirdParty) = .empty;
    for (try thirdPartyImports(ctx, input)) |imp| {
        const tp = tp_provider orelse return ctx.fail("third-party import {s} is not compiled by the Go workspace: run ./sindri sync", .{imp});
        const x = depsetField(tp, try ctx.print("x:{s}", .{imp}));
        const a = depsetField(tp, try ctx.print("a:{s}", .{imp}));
        const vetx = depsetField(tp, try ctx.print("vetx:{s}", .{imp}));
        if (x == null or a == null or vetx == null) return ctx.fail("third-party import {s} is not among the Go workspace's deps: run ./sindri sync", .{imp});
        try third.append(ctx.arena, .{ .path = imp, .x = x.?, .a = a.?, .vetx = vetx.? });
    }
    return .{ .ws = ws, .tools = tools.?, .packages = packages.items, .third_party = third.items };
}

pub const Kind = enum { library, binary, test_binary, vet };

pub const Plan = struct {
    input_depset: DepsetDecl,
    args: []const Arg,
};

fn fileOf(input: Input, id: u64) []const u8 {
    const files = target_mod.depsetFiles(input, id);
    return if (files.len == 0) "" else files[0];
}

fn filesOf(ctx: *Context, input: Input, ids: []const u64) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (ids) |id| try out.appendSlice(ctx.arena, target_mod.depsetFiles(input, id));
    return target_mod.dedup(ctx, out.items);
}

fn importOfThirdParty(ctx: *Context, tools: Tools, file: []const u8) Error![]const u8 {
    return importOfThirdPartyFile(ctx, tools, file, ".x");
}

fn importOfThirdPartyFile(ctx: *Context, tools: Tools, file: []const u8, suffix: []const u8) Error![]const u8 {
    const prefix = try ctx.print("{s}/", .{tools.third_party_dir});
    if (!std.mem.startsWith(u8, file, prefix) or !std.mem.endsWith(u8, file, suffix)) return ctx.fail("third-party file {s} is outside {s}", .{ file, tools.third_party_dir });
    return file[prefix.len .. file.len - suffix.len];
}

pub fn plan(ctx: *Context, input: Input, d: Deps, kind: Kind) Error!Plan {
    var trans: std.ArrayList(u64) = .empty;
    try trans.appendSlice(ctx.arena, &.{ d.tools.builder, d.tools.modinfo, d.tools.std_x });
    const links = kind == .binary or kind == .test_binary;
    const facts = kind == .library or kind == .vet;
    if (links) try trans.append(ctx.arena, d.tools.std_a);
    if (facts) try trans.append(ctx.arena, d.tools.std_vetx);
    var x_ids: std.ArrayList(u64) = .empty;
    var ext_ids: std.ArrayList(u64) = .empty;
    var a_ids: std.ArrayList(u64) = .empty;
    var vetx_ids: std.ArrayList(u64) = .empty;
    var ext_vetx_ids: std.ArrayList(u64) = .empty;
    for (d.packages) |p| {
        try x_ids.append(ctx.arena, if (kind == .test_binary) p.xs else p.x);
        if (links) try a_ids.append(ctx.arena, p.link);
        if (facts) try vetx_ids.append(ctx.arena, p.vetx);
        if (kind == .test_binary) {
            try ext_ids.append(ctx.arena, p.ext);
            try trans.append(ctx.arena, p.srcs);
        }
    }
    for (d.third_party) |t| {
        try ext_ids.append(ctx.arena, t.x);
        if (links) try a_ids.append(ctx.arena, t.a);
        if (facts) try ext_vetx_ids.append(ctx.arena, t.vetx);
    }
    try trans.appendSlice(ctx.arena, x_ids.items);
    try trans.appendSlice(ctx.arena, ext_ids.items);
    try trans.appendSlice(ctx.arena, a_ids.items);
    try trans.appendSlice(ctx.arena, vetx_ids.items);
    try trans.appendSlice(ctx.arena, ext_vetx_ids.items);

    var args: std.ArrayList(Arg) = .empty;
    try args.appendSlice(ctx.arena, &.{
        Arg.optOf("-modinfo", .{ .in = fileOf(input, d.tools.modinfo) }),
        Arg.optOf("-std-x", .{ .in = fileOf(input, d.tools.std_x) }),
    });
    if (links) for (target_mod.depsetFiles(input, d.tools.std_a)) |f| try args.append(ctx.arena, Arg.optOf("-std-a", .{ .in = f }));
    for (try filesOf(ctx, input, x_ids.items)) |f| try args.append(ctx.arena, Arg.optOf("-x", .{ .in = f }));
    for (try filesOf(ctx, input, ext_ids.items)) |f| try args.append(ctx.arena, Arg.optOf("-ext", .{ .lit = try ctx.print("{s}={s}", .{ try importOfThirdParty(ctx, d.tools, f), f }) }));
    for (try filesOf(ctx, input, a_ids.items)) |f| try args.append(ctx.arena, Arg.optOf("-a", .{ .in = f }));
    if (facts) {
        try args.append(ctx.arena, Arg.optOf("-std-vetx", .{ .in = fileOf(input, d.tools.std_vetx) }));
        for (try filesOf(ctx, input, vetx_ids.items)) |f| try args.append(ctx.arena, Arg.optOf("-vetx", .{ .in = f }));
        for (try filesOf(ctx, input, ext_vetx_ids.items)) |f| try args.append(ctx.arena, Arg.optOf("-ext-vetx", .{ .lit = try ctx.print("{s}={s}", .{ try importOfThirdPartyFile(ctx, d.tools, f, ".vetx"), f }) }));
    }
    try args.append(ctx.arena, Arg.optOf("-dir", .{ .lit = if (input.pkg.len == 0) "." else input.pkg }));
    return .{
        .input_depset = .{ .direct = input.src_artifact_ids, .transitive = try dedupIds(ctx, trans.items) },
        .args = args.items,
    };
}

fn dedupIds(ctx: *Context, ids: []const u64) Error![]const u64 {
    var out: std.ArrayList(u64) = .empty;
    for (ids) |id| {
        if (std.mem.indexOfScalar(u64, out.items, id) == null) try out.append(ctx.arena, id);
    }
    return out.items;
}

fn isToolsDep(dep: root.Dep) bool {
    return target_mod.provider(dep, go.workspace_provider_name) != null or target_mod.provider(dep, import_provider_name) != null;
}

pub fn dataDepset(ctx: *Context, input: Input, generated: []const []const u8) Error!DepsetDecl {
    var ids: std.ArrayList(u64) = .empty;
    for (input.deps) |dep| {
        if (isToolsDep(dep)) continue;
        const info = target_mod.provider(dep, "DefaultInfo") orelse continue;
        const files = target_mod.providerField(info, "files") orelse continue;
        if (files == .depset) try ids.append(ctx.arena, files.depset);
    }
    return .{ .direct = input.src_artifact_ids, .generated = generated, .transitive = try dedupIds(ctx, ids.items) };
}

pub fn srcArgs(ctx: *Context, input: Input) Error![]const Arg {
    const srcs = try target_mod.srcExecPaths(ctx, input);
    const out = try ctx.arena.alloc(Arg, srcs.len);
    for (srcs, out) |s, *o| o.* = .{ .in = s };
    return out;
}

pub fn builderSteps(ctx: *Context, input: Input, d: Deps, command: []const u8, args: []const Arg) Error![]const Step {
    const run = try (try (try Cmd.init(builder_program).arg(ctx, command)).args(ctx, args)).args(ctx, try srcArgs(ctx, input));
    return ctx.list(Step, &.{ try useBuilder(ctx, fileOf(input, d.tools.builder)), .{ .run = run } });
}

pub fn buildAction(ctx: *Context, input_depset: u64, d: Deps, steps: []const Step) Error!root.Action {
    return goActionOf(ctx, input_depset, plainWorkspace(d.ws), steps, &.{});
}

pub fn outputPath(ctx: *Context, input: Input, suffix: []const u8) Error![]const u8 {
    return target_mod.qualify(ctx, input, try ctx.print("{s}{s}", .{ input.name, suffix }));
}

pub fn runSpec(ctx: *Context, input_depset: u64, steps: []const Step) Error!root.RunSpec {
    return .{
        .entrypoint = try action.render(ctx, steps, .workspace),
        .pass_through_env = &go.pass_through_env,
        .input_depset = input_depset,
    };
}

pub fn library(ctx: *Context, input: Input) Error!Output {
    const d = try deps(ctx, input);
    _ = try go.packagePattern(ctx, input, d.ws);
    const p = try plan(ctx, input, d, .library);
    const x = try outputPath(ctx, input, ".x");
    const a = try outputPath(ctx, input, ".a");
    const vetx = try outputPath(ctx, input, ".vetx");
    var ds: DepsetList = .{};
    const files_d = try ds.add(ctx, try dataDepset(ctx, input, &.{}));
    const in_d = try ds.add(ctx, p.input_depset);
    var pkg_x: std.ArrayList(u64) = .empty;
    var pkg_link: std.ArrayList(u64) = .empty;
    var pkg_srcs: std.ArrayList(u64) = .empty;
    var pkg_ext: std.ArrayList(u64) = .empty;
    for (d.packages) |dep| {
        try pkg_x.append(ctx.arena, dep.xs);
        try pkg_link.append(ctx.arena, dep.link);
        try pkg_srcs.append(ctx.arena, dep.srcs);
        try pkg_ext.append(ctx.arena, dep.ext);
    }
    for (d.third_party) |t| {
        try pkg_link.append(ctx.arena, t.a);
        try pkg_ext.append(ctx.arena, t.x);
    }
    const x_d = try ds.add(ctx, .{ .generated = try ctx.list([]const u8, &.{x}) });
    const vetx_d = try ds.add(ctx, .{ .generated = try ctx.list([]const u8, &.{vetx}) });
    const xs_d = try ds.add(ctx, .{ .generated = try ctx.list([]const u8, &.{x}), .transitive = pkg_x.items });
    const link_d = try ds.add(ctx, .{ .generated = try ctx.list([]const u8, &.{a}), .transitive = pkg_link.items });
    const srcs_d = try ds.add(ctx, .{ .direct = input.src_artifact_ids, .transitive = pkg_srcs.items });
    const ext_d = try ds.add(ctx, .{ .transitive = pkg_ext.items });
    const args = try ctx.concat(Arg, &.{ p.args, &.{ Arg.optOf("-o", .{ .out = x }), Arg.optOf("-linkobj", .{ .out = a }), Arg.optOf("-vetx-o", .{ .out = vetx }) } });
    const act = try buildAction(ctx, in_d, d, try builderSteps(ctx, input, d, "compile", args));
    return .{
        .depsets = ds.items.items,
        .actions = try ctx.list(root.Action, &.{act}),
        .providers = try ctx.list(Provider, &.{
            try target_mod.defaultInfo(ctx, files_d),
            try packageProvider(ctx, .{ .x = x_d, .vetx = vetx_d, .xs = xs_d, .link = link_d, .srcs = srcs_d, .ext = ext_d }),
        }),
    };
}

pub fn binary(ctx: *Context, input: Input, out_path: []const u8) Error!Output {
    const d = try deps(ctx, input);
    _ = try go.packagePattern(ctx, input, d.ws);
    const p = try plan(ctx, input, d, .binary);
    var ds: DepsetList = .{};
    const in_d = try ds.add(ctx, p.input_depset);
    const out_d = try ds.add(ctx, .{ .generated = try ctx.list([]const u8, &.{out_path}) });
    const args = try ctx.concat(Arg, &.{ p.args, &.{Arg.optOf("-o", .{ .out = out_path })} });
    const act = try buildAction(ctx, in_d, d, try builderSteps(ctx, input, d, "binary", args));
    return .{
        .depsets = ds.items.items,
        .actions = try ctx.list(root.Action, &.{act}),
        .run_spec = try runSpec(ctx, out_d, try ctx.list(Step, &.{.{ .copy_to_workspace = try ctx.list([]const u8, &.{out_path}) }})),
        .providers = try ctx.list(Provider, &.{try target_mod.defaultInfo(ctx, out_d)}),
    };
}

pub fn testTarget(ctx: *Context, input: Input) Error!Output {
    const d = try deps(ctx, input);
    _ = try go.packagePattern(ctx, input, d.ws);
    const p = try plan(ctx, input, d, .test_binary);
    const bin = try outputPath(ctx, input, ".test");
    var ds: DepsetList = .{};
    const in_d = try ds.add(ctx, p.input_depset);
    const run_d = try ds.add(ctx, try dataDepset(ctx, input, try ctx.list([]const u8, &.{bin})));
    const args = try ctx.concat(Arg, &.{ p.args, &.{Arg.optOf("-o", .{ .out = bin })} });
    const build = try buildAction(ctx, in_d, d, try builderSteps(ctx, input, d, "test", args));
    const run_steps = [_]Step{.{ .script = .{
        .lines = &.{
            "TEST_BIN=\"$PWD/$TEST_BIN\"",
            "GOROOT=\"$(go env GOROOT)\"",
            "export GOROOT",
            "cd \"$TEST_DIR\"",
            "exec \"$TEST_BIN\" -test.paniconexit0 -test.timeout=\"$TEST_TIMEOUT\"",
        },
        .vars = try ctx.list(ScriptVar, &.{
            .{ .name = "TEST_BIN", .value = .{ .in = bin } },
            .{ .name = "TEST_DIR", .value = .{ .lit = if (input.pkg.len == 0) "." else input.pkg } },
            .{ .name = "TEST_TIMEOUT", .value = .{ .lit = test_timeout } },
        }),
    } }};
    const run = try buildAction(ctx, run_d, d, &run_steps);
    return .{
        .depsets = ds.items.items,
        .actions = try ctx.list(root.Action, &.{ build, run }),
        .run_spec = .{ .entrypoint = try action.render(ctx, &.{}, .workspace), .pass_through_env = &go.pass_through_env, .input_depset = run_d, .exec = .target },
        .providers = try ctx.list(Provider, &.{ try target_mod.defaultInfo(ctx, run_d), target_mod.test_info }),
    };
}

pub fn vetTarget(ctx: *Context, input: Input) Error!Output {
    const d = try deps(ctx, input);
    _ = try go.packagePattern(ctx, input, d.ws);
    const p = try plan(ctx, input, d, .vet);
    const stamp = try outputPath(ctx, input, ".stamp");
    var ds: DepsetList = .{};
    const in_d = try ds.add(ctx, p.input_depset);
    const out_d = try ds.add(ctx, .{ .generated = try ctx.list([]const u8, &.{stamp}) });
    const args = try ctx.concat(Arg, &.{ p.args, &.{Arg.optOf("-o", .{ .out = stamp })} });
    const act = try buildAction(ctx, in_d, d, try builderSteps(ctx, input, d, "vet", args));
    return .{
        .depsets = ds.items.items,
        .actions = try ctx.list(root.Action, &.{act}),
        .run_spec = try runSpec(ctx, out_d, &.{}),
        .providers = try ctx.list(Provider, &.{ try target_mod.defaultInfo(ctx, out_d), .{ .name = "CheckInfo" } }),
    };
}

pub fn thirdPartyTarget(ctx: *Context, input: Input) Error!Output {
    const path = try attr.requiredString(ctx, input, "importpath");
    if (path.len == 0) return ctx.fail("attribute 'importpath' must not be empty", .{});
    if (input.srcs.len > 0) return ctx.fail("a go_third_party target has no srcs: its package comes from the Go workspace's store", .{});
    return .{
        .depsets = try ctx.list(DepsetDecl, &.{.{}}),
        .providers = try ctx.list(Provider, &.{ try target_mod.defaultInfo(ctx, 0), try importProvider(ctx, path) }),
    };
}

const testing = @import("testing.zig");

pub const fixture_tools: Tools = .{ .builder = 20, .modinfo = 21, .std_x = 22, .std_a = 23, .std_vetx = 24, .third_party_dir = "go-workspace.third_party" };

pub const Fixture = struct {
    deps: []const root.Dep,
    files: []const root.DepsetFiles,
};

pub fn workspaceFixture(ctx: *Context, ws: go.Workspace, imports: []const []const u8) Error!Fixture {
    var fields: std.ArrayList(ProviderField) = .empty;
    var files: std.ArrayList(root.DepsetFiles) = .empty;
    try files.appendSlice(ctx.arena, &.{
        .{ .key = 20, .value = &.{"go-workspace.go-builder"} },
        .{ .key = 21, .value = &.{"go-workspace.modinfo"} },
        .{ .key = 22, .value = &.{"go-workspace.std.x.tar"} },
        .{ .key = 23, .value = &.{ "go-workspace.std.a0.tar", "go-workspace.std.a1.tar", "go-workspace.std.a2.tar", "go-workspace.std.a3.tar" } },
        .{ .key = 24, .value = &.{"go-workspace.std.vetx.tar"} },
    });
    var deps_list: std.ArrayList(root.Dep) = .empty;
    for (imports, 0..) |imp, i| {
        const x: u64 = 30 + 3 * i;
        try fields.append(ctx.arena, .{ .key = try ctx.print("x:{s}", .{imp}), .value = .{ .depset = x } });
        try fields.append(ctx.arena, .{ .key = try ctx.print("a:{s}", .{imp}), .value = .{ .depset = x + 1 } });
        try fields.append(ctx.arena, .{ .key = try ctx.print("vetx:{s}", .{imp}), .value = .{ .depset = x + 2 } });
        try files.append(ctx.arena, .{ .key = x, .value = try ctx.list([]const u8, &.{try ctx.print("go-workspace.third_party/{s}.x", .{imp})}) });
        try files.append(ctx.arena, .{ .key = x + 1, .value = try ctx.list([]const u8, &.{try ctx.print("go-workspace.third_party/{s}.a.tar", .{imp})}) });
        try files.append(ctx.arena, .{ .key = x + 2, .value = try ctx.list([]const u8, &.{try ctx.print("go-workspace.third_party/{s}.vetx", .{imp})}) });
        try deps_list.append(ctx.arena, .{ .label = try ctx.print("//:{s}", .{imp}), .providers = try ctx.list(Provider, &.{ try target_mod.defaultInfo(ctx, 8), try importProvider(ctx, imp) }) });
    }
    try deps_list.append(ctx.arena, .{ .label = "//:go-workspace", .providers = try ctx.list(Provider, &.{
        try target_mod.defaultInfo(ctx, 9),
        try go.workspaceProvider(ctx, ws),
        try toolsProvider(ctx, fixture_tools),
        .{ .name = third_party_provider_name, .fields = fields.items },
    }) });
    return .{ .deps = deps_list.items, .files = files.items };
}

pub fn libraryFixture(ctx: *Context, dir: []const u8, name: []const u8, first: u64) Error!Fixture {
    const x = try ctx.print("{s}/{s}.x", .{ dir, name });
    const a = try ctx.print("{s}/{s}.a", .{ dir, name });
    return .{
        .deps = try ctx.list(root.Dep, &.{.{ .label = try ctx.print("//{s}:{s}", .{ dir, name }), .providers = try ctx.list(Provider, &.{
            try target_mod.defaultInfo(ctx, first),
            try packageProvider(ctx, .{ .x = first + 1, .xs = first + 2, .link = first + 3, .srcs = first + 4, .ext = first + 5, .vetx = first + 6 }),
        }) }}),
        .files = try ctx.list(root.DepsetFiles, &.{
            .{ .key = first + 1, .value = try ctx.list([]const u8, &.{x}) },
            .{ .key = first + 2, .value = try ctx.list([]const u8, &.{x}) },
            .{ .key = first + 3, .value = try ctx.list([]const u8, &.{ a, "go-workspace.third_party/rsc.io/quote/v3.a.tar" }) },
            .{ .key = first + 4, .value = try ctx.list([]const u8, &.{try ctx.print("{s}/{s}.go", .{ dir, name })}) },
            .{ .key = first + 5, .value = try ctx.list([]const u8, &.{"go-workspace.third_party/rsc.io/quote/v3.x"}) },
            .{ .key = first + 6, .value = try ctx.list([]const u8, &.{try ctx.print("{s}/{s}.vetx", .{ dir, name })}) },
        }),
    };
}

pub fn joinFixtures(ctx: *Context, input: Input, parts: []const Fixture) Error!Input {
    var out = input;
    var d: std.ArrayList(root.Dep) = .empty;
    var f: std.ArrayList(root.DepsetFiles) = .empty;
    for (parts) |p| {
        try d.appendSlice(ctx.arena, p.deps);
        try f.appendSlice(ctx.arena, p.files);
    }
    out.deps = d.items;
    out.depset_files = f.items;
    return out;
}

fn scriptOf(a: root.Action) []const u8 {
    return a.argv[2];
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedEqual;
    }
}

test "the builder is written from its embedded sources, none of which closes the heredoc" {
    for (builder_sources) |f| {
        try std.testing.expect(std.mem.indexOf(u8, f[1], "\n" ++ heredoc_end ++ "\n") == null);
    }
    try std.testing.expect(root.contains(&build_builder_lines, "(cd \"$GO_BUILDER_SRC\" && GOWORK=off go build -trimpath -o \"$GO_BUILDER_OUT\" .)"));
}

test "a workspace builds the builder, its modules' info and the standard library without its store, then its third-party imports with it" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const selectors = try workspaceFixture(ctx, .{ .dir = "", .work = false, .store = "" }, &.{ "rsc.io/quote/v3", "github.com/google/uuid" });
    var input: Input = .{ .label = "//:go-workspace", .name = "go-workspace", .srcs = &.{ "go.mod", "go.sum" }, .src_artifact_ids = &.{ 1, 2 } };
    input.deps = selectors.deps[0..2];
    const out = try workspaceOutput(ctx, input);
    try std.testing.expectEqual(@as(usize, 4), out.actions.len);
    for (out.actions) |a| try std.testing.expectEqual(root.Exec.target, a.exec);
    for (out.actions[0..3]) |a| {
        try std.testing.expectEqual(@as(usize, 0), a.stores.len);
        try expectContains(scriptOf(a), "export GOWORK=off");
    }
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"go-workspace.go-builder"}), out.actions[0].outputs);
    try expectContains(scriptOf(out.actions[1]), "'go-builder' 'modinfo' '-o' 'go-workspace.modinfo' 'go.mod'");
    try std.testing.expectEqualDeep(DepsetDecl{ .direct = &.{1}, .generated = &.{"go-workspace.go-builder"} }, out.depsets[out.actions[1].input_depset]);
    try expectContains(scriptOf(out.actions[2]), "'go-builder' 'stdlib' '-std-x' 'go-workspace.std.x.tar' '-std-a' 'go-workspace.std.a0.tar' '-std-a' 'go-workspace.std.a1.tar' '-std-a' 'go-workspace.std.a2.tar' '-std-a' 'go-workspace.std.a3.tar' '-std-vetx' 'go-workspace.std.vetx.tar'");
    const tp = out.actions[3];
    try std.testing.expectEqualDeep(@as([]const root.StoreRequest, &.{.{ .role = "go_modules", .label = "//:go-workspace" }}), tp.stores);
    try expectContains(scriptOf(tp), "'go-builder' 'thirdparty' '-std-x' 'go-workspace.std.x.tar' '-std-vetx' 'go-workspace.std.vetx.tar' '-o' 'go-workspace.third_party' 'github.com/google/uuid' 'rsc.io/quote/v3'");
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "go-workspace.third_party/github.com/google/uuid.x", "go-workspace.third_party/github.com/google/uuid.a.tar", "go-workspace.third_party/github.com/google/uuid.vetx", "go-workspace.third_party/rsc.io/quote/v3.x", "go-workspace.third_party/rsc.io/quote/v3.a.tar", "go-workspace.third_party/rsc.io/quote/v3.vetx" }), tp.outputs);
    try std.testing.expectEqualDeep(DepsetDecl{ .direct = &.{ 1, 2 }, .generated = &.{ "go-workspace.go-builder", "go-workspace.std.x.tar", "go-workspace.std.vetx.tar" } }, out.depsets[tp.input_depset]);
    const tools = decodeTools(target_mod.provider(.{ .label = "x", .providers = out.providers }, tools_provider_name).?).?;
    try std.testing.expectEqualStrings("go-workspace.third_party", tools.third_party_dir);
    try std.testing.expectEqualDeep(DepsetDecl{ .generated = &.{ "go-workspace.std.a0.tar", "go-workspace.std.a1.tar", "go-workspace.std.a2.tar", "go-workspace.std.a3.tar" } }, out.depsets[tools.std_a]);
    const third = target_mod.provider(.{ .label = "x", .providers = out.providers }, third_party_provider_name).?;
    try std.testing.expectEqualDeep(DepsetDecl{ .generated = &.{"go-workspace.third_party/rsc.io/quote/v3.x"} }, out.depsets[depsetField(third, "x:rsc.io/quote/v3").?]);
    try std.testing.expectEqualDeep(DepsetDecl{ .generated = &.{"go-workspace.third_party/rsc.io/quote/v3.vetx"} }, out.depsets[depsetField(third, "vetx:rsc.io/quote/v3").?]);
    try std.testing.expectEqualDeep(DepsetDecl{ .generated = &.{"go-workspace.std.vetx.tar"} }, out.depsets[tools.std_vetx]);
}

test "a go.work workspace passes go.work to modinfo, and a workspace without a store refuses third-party imports" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const work: Input = .{ .label = "//w:go-workspace", .pkg = "w", .name = "go-workspace", .srcs = &.{ "a/go.mod", "a/go.sum", "go.work", "lib/go.mod" }, .src_artifact_ids = &.{ 1, 2, 3, 4 } };
    const out = try workspaceOutput(ctx, work);
    try std.testing.expectEqual(@as(usize, 3), out.actions.len);
    try expectContains(scriptOf(out.actions[1]), "'go-builder' 'modinfo' '-o' 'w/go-workspace.modinfo' '-work' 'w/go.work' 'w/a/go.mod' 'w/lib/go.mod'");
    try std.testing.expectEqualDeep(@as([]const u64, &.{ 1, 3, 4 }), out.depsets[out.actions[1].input_depset].direct);
    const selectors = try workspaceFixture(ctx, .{ .dir = "", .work = false, .store = "" }, &.{"rsc.io/quote/v3"});
    var bare: Input = .{ .label = "//:go-workspace", .name = "go-workspace", .srcs = &.{"go.mod"}, .src_artifact_ids = &.{1} };
    bare.deps = selectors.deps[0..1];
    try std.testing.expectError(error.RuleFailed, workspaceOutput(ctx, bare));
    try std.testing.expectEqualStrings("third-party imports need a store, but no go.sum or go.work.sum is among srcs: rsc.io/quote/v3", ctx.message);
}

test "a library compiles against its direct deps' export data and facts and exposes its export data, facts, link archives, sources and third-party exports" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const ws = try workspaceFixture(ctx, .{ .dir = "", .work = false, .store = "//:go-workspace" }, &.{"rsc.io/quote/v3"});
    const dep = try libraryFixture(ctx, "libs/go/greeting", "greeting", 40);
    const input = try joinFixtures(ctx, .{ .pkg = "libs/go/quote", .name = "quote", .srcs = &.{ "quote.go", "data/q.txt" }, .src_artifact_ids = &.{ 4, 5 } }, &.{ ws, dep });
    const out = try library(ctx, input);
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "libs/go/quote/quote.x", "libs/go/quote/quote.a", "libs/go/quote/quote.vetx" }), a.outputs);
    try std.testing.expectEqual(@as(usize, 0), a.stores.len);
    try expectContains(scriptOf(a), "'go-builder' 'compile' '-modinfo' 'go-workspace.modinfo' '-std-x' 'go-workspace.std.x.tar' '-x' 'libs/go/greeting/greeting.x' '-ext' 'rsc.io/quote/v3=go-workspace.third_party/rsc.io/quote/v3.x' '-std-vetx' 'go-workspace.std.vetx.tar' '-vetx' 'libs/go/greeting/greeting.vetx' '-ext-vetx' 'rsc.io/quote/v3=go-workspace.third_party/rsc.io/quote/v3.vetx' '-dir' 'libs/go/quote' '-o' 'libs/go/quote/quote.x' '-linkobj' 'libs/go/quote/quote.a' '-vetx-o' 'libs/go/quote/quote.vetx' 'libs/go/quote/quote.go' 'libs/go/quote/data/q.txt'");
    try std.testing.expectEqualDeep(DepsetDecl{ .direct = &.{ 4, 5 }, .transitive = &.{ 20, 21, 22, 24, 41, 30, 46, 32 } }, out.depsets[a.input_depset]);
    const pkg = decodePackage(target_mod.provider(.{ .label = "x", .providers = out.providers }, package_provider_name).?).?;
    try std.testing.expectEqualDeep(DepsetDecl{ .generated = &.{"libs/go/quote/quote.x"}, .transitive = &.{42} }, out.depsets[pkg.xs]);
    try std.testing.expectEqualDeep(DepsetDecl{ .generated = &.{"libs/go/quote/quote.vetx"} }, out.depsets[pkg.vetx]);
    try std.testing.expectEqualDeep(DepsetDecl{ .generated = &.{"libs/go/quote/quote.a"}, .transitive = &.{ 43, 31 } }, out.depsets[pkg.link]);
    try std.testing.expectEqualDeep(DepsetDecl{ .direct = &.{ 4, 5 }, .transitive = &.{44} }, out.depsets[pkg.srcs]);
    try std.testing.expectEqualDeep(DepsetDecl{ .transitive = &.{ 45, 30 } }, out.depsets[pkg.ext]);
    try std.testing.expectEqualDeep(DepsetDecl{ .direct = &.{ 4, 5 }, .transitive = &.{40} }, out.depsets[target_mod.providerField(out.providers[0], "files").?.depset]);
}

test "a test links a binary from the closure's archives and runs it in the package directory in its own action" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const ws = try workspaceFixture(ctx, .{ .dir = "", .work = false, .store = "//:go-workspace" }, &.{});
    const dep = try libraryFixture(ctx, "libs/go/greeting", "greeting", 40);
    const input = try joinFixtures(ctx, .{ .pkg = "libs/go/quote", .name = "test", .srcs = &.{ "quote.go", "quote_test.go" }, .src_artifact_ids = &.{ 4, 5 } }, &.{ ws, dep });
    const out = try testTarget(ctx, input);
    try std.testing.expectEqual(@as(usize, 2), out.actions.len);
    const build = out.actions[0];
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"libs/go/quote/test.test"}), build.outputs);
    try expectContains(scriptOf(build), "'go-builder' 'test' '-modinfo' 'go-workspace.modinfo' '-std-x' 'go-workspace.std.x.tar' '-std-a' 'go-workspace.std.a0.tar' '-std-a' 'go-workspace.std.a1.tar' '-std-a' 'go-workspace.std.a2.tar' '-std-a' 'go-workspace.std.a3.tar' '-x' 'libs/go/greeting/greeting.x' '-ext' 'rsc.io/quote/v3=go-workspace.third_party/rsc.io/quote/v3.x' '-a' 'libs/go/greeting/greeting.a' '-a' 'go-workspace.third_party/rsc.io/quote/v3.a.tar' '-dir' 'libs/go/quote' '-o' 'libs/go/quote/test.test' 'libs/go/quote/quote.go' 'libs/go/quote/quote_test.go'");
    try std.testing.expectEqual(root.Exec.target, build.exec);
    const run = out.actions[1];
    try std.testing.expectEqual(root.Exec.target, run.exec);
    try std.testing.expectEqual(@as(usize, 0), run.outputs.len);
    try std.testing.expectEqualDeep(DepsetDecl{ .direct = &.{ 4, 5 }, .generated = &.{"libs/go/quote/test.test"}, .transitive = &.{40} }, out.depsets[run.input_depset]);
    try expectContains(scriptOf(run), "TEST_BIN='libs/go/quote/test.test'\nTEST_DIR='libs/go/quote'\nTEST_TIMEOUT='10m0s'\nTEST_BIN=\"$PWD/$TEST_BIN\"\nGOROOT=\"$(go env GOROOT)\"\nexport GOROOT\ncd \"$TEST_DIR\"\nexec \"$TEST_BIN\" -test.paniconexit0 -test.timeout=\"$TEST_TIMEOUT\"");
    try std.testing.expect(std.mem.indexOf(u8, scriptOf(run), "SINDRI_TOOLCHAIN_GO_MODULES") == null);
    try std.testing.expectEqualStrings("TestInfo", out.providers[1].name);
}

test "vet reads its direct deps' export data and facts and stamps the package" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const ws = try workspaceFixture(ctx, .{ .dir = "", .work = false, .store = "//:go-workspace" }, &.{"rsc.io/quote/v3"});
    const dep = try libraryFixture(ctx, "libs/go/greeting", "greeting", 40);
    const input = try joinFixtures(ctx, .{ .pkg = "", .name = "vet", .srcs = &.{"main.go"}, .src_artifact_ids = &.{4} }, &.{ ws, dep });
    const out = try vetTarget(ctx, input);
    const a = out.actions[0];
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"vet.stamp"}), a.outputs);
    try expectContains(scriptOf(a), "'go-builder' 'vet' '-modinfo' 'go-workspace.modinfo' '-std-x' 'go-workspace.std.x.tar' '-x' 'libs/go/greeting/greeting.x' '-ext' 'rsc.io/quote/v3=go-workspace.third_party/rsc.io/quote/v3.x' '-std-vetx' 'go-workspace.std.vetx.tar' '-vetx' 'libs/go/greeting/greeting.vetx' '-ext-vetx' 'rsc.io/quote/v3=go-workspace.third_party/rsc.io/quote/v3.vetx' '-dir' '.' '-o' 'vet.stamp' 'main.go'");
    try std.testing.expectEqualDeep(DepsetDecl{ .direct = &.{4}, .transitive = &.{ 20, 21, 22, 24, 41, 30, 46, 32 } }, out.depsets[a.input_depset]);
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);
}

test "a third-party import the workspace does not compile, or a workspace from older rules, fails with the fix" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const ws = try workspaceFixture(ctx, .{ .dir = "", .work = false, .store = "//:go-workspace" }, &.{});
    var input = try joinFixtures(ctx, .{ .pkg = "a", .name = "a", .srcs = &.{"a.go"}, .src_artifact_ids = &.{4} }, &.{ws});
    input.deps = try ctx.concat(root.Dep, &.{ input.deps, &.{.{ .label = "//:x", .providers = try ctx.list(Provider, &.{try importProvider(ctx, "example.com/x")}) }} });
    try std.testing.expectError(error.RuleFailed, library(ctx, input));
    try std.testing.expectEqualStrings("third-party import example.com/x is not among the Go workspace's deps: run ./sindri sync", ctx.message);
    const old: Input = .{ .pkg = "a", .name = "a", .srcs = &.{"a.go"}, .src_artifact_ids = &.{4}, .deps = try ctx.list(root.Dep, &.{try go.workspaceDep(ctx, "//:go-workspace", .{ .dir = "", .work = false, .store = "" })}) };
    try std.testing.expectError(error.RuleFailed, library(ctx, old));
    try std.testing.expectEqualStrings("dep //:go-workspace provides GoWorkspaceInfo but not GoToolsInfo: it was built by older Go rules", ctx.message);
}

test "a go_third_party target names its import path and has no sources" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const ok = try t.withAttrs(.{ .name = "rsc.io_quote_v3" }, &.{.{ "importpath", testing.str("rsc.io/quote/v3") }});
    const out = try thirdPartyTarget(ctx, ok);
    try std.testing.expectEqualDeep(@as(?[]const []const u8, &.{"rsc.io/quote/v3"}), try thirdPartyImports(ctx, .{ .deps = &.{.{ .label = "//:rsc.io_quote_v3", .providers = out.providers }} }));
    try std.testing.expectError(error.RuleFailed, thirdPartyTarget(ctx, .{ .name = "x" }));
    var with_srcs = ok;
    with_srcs.srcs = &.{"a.go"};
    try std.testing.expectError(error.RuleFailed, thirdPartyTarget(ctx, with_srcs));
}
