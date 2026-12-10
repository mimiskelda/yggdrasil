const std = @import("std");
const root = @import("root.zig");
const attr = @import("attr.zig");
const target = @import("target.zig");
const toolchain = @import("toolchain.zig");
const Context = root.Context;
const Error = root.Error;
const Input = root.Input;
const Output = root.Output;
const Provider = root.Provider;
const StoreDef = root.StoreDef;
const StoreRequest = root.StoreRequest;

pub const provider_name = "StoreInfo";

pub const StoreInfo = struct { label: []const u8, plugin: []const u8 };

pub const Defined = struct { def: StoreDef, provider: Provider };

pub fn provider(ctx: *Context, info: StoreInfo) Error!Provider {
    return .{ .name = provider_name, .fields = try ctx.list(root.ProviderField, &.{
        .{ .key = "label", .value = .{ .string = info.label } },
        .{ .key = "plugin", .value = .{ .string = info.plugin } },
    }) };
}

pub fn decode(p: Provider) ?StoreInfo {
    const label = target.providerField(p, "label") orelse return null;
    const plugin = target.providerField(p, "plugin") orelse return null;
    if (label != .string or plugin != .string) return null;
    return .{ .label = label.string, .plugin = plugin.string };
}

pub fn define(ctx: *Context, input: Input, plugin: []const u8, lockfiles: []const []const u8) Error!Defined {
    if (plugin.len == 0) return ctx.fail("a store needs a plugin name", .{});
    if (lockfiles.len == 0) return ctx.fail("a store needs at least one lock file among its srcs", .{});
    const paths = try ctx.arena.alloc([]const u8, lockfiles.len);
    for (lockfiles, paths, 0..) |file, *path, i| {
        if (!root.contains(input.srcs, file)) return ctx.fail("lock file '{s}' is not one of the target's srcs", .{file});
        if (root.contains(lockfiles[0..i], file)) return ctx.fail("lock file '{s}' is named twice", .{file});
        path.* = if (input.pkg.len == 0) file else try ctx.print("{s}/{s}", .{ input.pkg, file });
    }
    return .{ .def = .{ .plugin = plugin, .lockfiles = paths }, .provider = try provider(ctx, .{ .label = input.label, .plugin = plugin }) };
}

pub fn addDefinition(ctx: *Context, out: Output, defined: Defined) Error!Output {
    var result = out;
    result.providers = try ctx.concat(Provider, &.{ out.providers, &.{defined.provider} });
    result.store = defined.def;
    return result;
}

pub fn requests(ctx: *Context, input: Input, key: []const u8) Error![]const StoreRequest {
    const entries = try attr.optionalStringList(ctx, input, key);
    const out = try ctx.arena.alloc(StoreRequest, entries.len);
    for (entries, out, 0..) |entry, *req, i| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return ctx.fail("attribute '{s}' entries must be ROLE=LABEL, got '{s}'", .{ key, entry });
        const role = entry[0..eq];
        if (!toolchain.isName(role)) return ctx.fail("attribute '{s}': role '{s}' must be a lowercase letter, then [a-z0-9_]", .{ key, role });
        for (out[0..i]) |prev| if (std.mem.eql(u8, prev.role, role)) return ctx.fail("attribute '{s}' names role '{s}' twice", .{ key, role });
        const label = try canonicalLabel(ctx, input, key, entry[eq + 1 ..]);
        req.* = .{ .role = role, .label = try storeDep(ctx, input, key, label) };
    }
    return out;
}

fn canonicalLabel(ctx: *Context, input: Input, key: []const u8, label: []const u8) Error![]const u8 {
    if (std.mem.startsWith(u8, label, "//")) {
        const colon = std.mem.indexOfScalar(u8, label, ':') orelse return badLabel(ctx, key, label);
        if (colon + 1 == label.len) return badLabel(ctx, key, label);
        return label;
    }
    if (label.len > 1 and label[0] == ':') return ctx.print("//{s}{s}", .{ input.pkg, label });
    return badLabel(ctx, key, label);
}

fn badLabel(ctx: *Context, key: []const u8, label: []const u8) Error {
    return ctx.fail("attribute '{s}': label '{s}' must be //<package>:<name> or :<name>", .{ key, label });
}

fn storeDep(ctx: *Context, input: Input, key: []const u8, label: []const u8) Error![]const u8 {
    for (input.deps) |dep| {
        if (!std.mem.eql(u8, dep.label, label)) continue;
        const p = target.provider(dep, provider_name) orelse return ctx.fail("attribute '{s}': {s} defines no store (it has no {s} provider)", .{ key, label, provider_name });
        if (decode(p) == null) return ctx.fail("dep {s} has a malformed {s} provider", .{ label, provider_name });
        return dep.label;
    }
    return ctx.fail("attribute '{s}': {s} is not in this target's deps; add it to deps", .{ key, label });
}

const testing = @import("testing.zig");

fn storeDepOf(comptime label: []const u8, comptime plugin: []const u8) root.Dep {
    return comptime .{ .label = label, .providers = &.{
        .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 1 } }} },
        .{ .name = provider_name, .fields = &.{ .{ .key = "label", .value = .{ .string = label } }, .{ .key = "plugin", .value = .{ .string = plugin } } } },
    } };
}

const lock_files: Input = .{ .label = "//libs/go:store", .pkg = "libs/go", .name = "store", .srcs = &.{ "go.mod", "go.sum", "go.work.sum" }, .src_artifact_ids = &.{ 1, 2, 3 } };

test "define turns the chosen srcs into workspace paths, in order, and names the defining target" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const defined = try define(ctx, lock_files, "go", &.{ "go.work.sum", "go.sum" });
    try std.testing.expectEqualDeep(StoreDef{ .plugin = "go", .lockfiles = &.{ "libs/go/go.work.sum", "libs/go/go.sum" } }, defined.def);
    try std.testing.expectEqualDeep(StoreInfo{ .label = "//libs/go:store", .plugin = "go" }, decode(defined.provider).?);
    var at_root = lock_files;
    at_root.pkg = "";
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"go.sum"}), (try define(ctx, at_root, "go", &.{"go.sum"})).def.lockfiles);
    const out = try addDefinition(ctx, try target.sourceGroup(ctx, lock_files), defined);
    try std.testing.expectEqualStrings(
        \\{"depsets":[{"direct":[1,2,3],"generated":[],"transitive":[]}],"actions":[],"run_spec":null,"providers":[{"name":"DefaultInfo","fields":[{"key":"files","value":{"type":"depset","value":0}}]},{"name":"StoreInfo","fields":[{"key":"label","value":{"type":"string","value":"//libs/go:store"}},{"key":"plugin","value":{"type":"string","value":"go"}}]}],"externals":[],"store":{"plugin":"go","lockfiles":["libs/go/go.work.sum","libs/go/go.sum"]}}
    , try t.encode(out));
}

test "define needs a plugin and lock files that are the target's own srcs, each once" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    try std.testing.expectError(error.RuleFailed, define(ctx, lock_files, "", &.{"go.sum"}));
    try std.testing.expectEqualStrings("a store needs a plugin name", ctx.message);
    try std.testing.expectError(error.RuleFailed, define(ctx, lock_files, "go", &.{}));
    try std.testing.expectEqualStrings("a store needs at least one lock file among its srcs", ctx.message);
    try std.testing.expectError(error.RuleFailed, define(ctx, lock_files, "go", &.{ "go.sum", "libs/go/go.sum" }));
    try std.testing.expectEqualStrings("lock file 'libs/go/go.sum' is not one of the target's srcs", ctx.message);
    try std.testing.expectError(error.RuleFailed, define(ctx, lock_files, "go", &.{ "go.sum", "go.mod", "go.sum" }));
    try std.testing.expectEqualStrings("lock file 'go.sum' is named twice", ctx.message);
}

test "the provider round-trips through decode" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const info: StoreInfo = .{ .label = "//:store", .plugin = "rust" };
    try std.testing.expectEqualDeep(info, decode(try provider(&t.ctx, info)).?);
    try std.testing.expectEqual(@as(?StoreInfo, null), decode(.{ .name = provider_name, .fields = &.{.{ .key = "label", .value = .{ .string = "//:store" } }} }));
}

const consumer: Input = .{
    .label = "//libs/zig/plugin-go:fixtures",
    .pkg = "libs/zig/plugin-go",
    .deps = &.{
        storeDepOf("//libs/zig/plugin-go:fixture-single-store", "go"),
        storeDepOf("//:root-store", "rust"),
        .{ .label = "//libs/zig/plugin-go:files", .providers = &.{.{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 2 } }} }} },
        .{ .label = "//libs/zig/plugin-go:broken", .providers = &.{.{ .name = provider_name }} },
    },
};

test "requests resolve absolute and package-relative labels to the deps that define stores" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const in = try t.withAttrs(consumer, &.{.{ "stores", try t.strs(&.{ "go_fixture_single=:fixture-single-store", "cargo2=//:root-store" }) }});
    try std.testing.expectEqualDeep(@as([]const StoreRequest, &.{
        .{ .role = "go_fixture_single", .label = "//libs/zig/plugin-go:fixture-single-store" },
        .{ .role = "cargo2", .label = "//:root-store" },
    }), try requests(&t.ctx, in, "stores"));
    try std.testing.expectEqual(@as(usize, 0), (try requests(&t.ctx, consumer, "stores")).len);
    const single = try t.withAttrs(consumer, &.{.{ "stores", testing.str("go=//libs/zig/plugin-go:fixture-single-store") }});
    try std.testing.expectEqualDeep(@as([]const StoreRequest, &.{.{ .role = "go", .label = "//libs/zig/plugin-go:fixture-single-store" }}), try requests(&t.ctx, single, "stores"));
    var at_root = consumer;
    at_root.pkg = "";
    const relative_root = try t.withAttrs(at_root, &.{.{ "stores", testing.str("r=:root-store") }});
    try std.testing.expectEqualDeep(@as([]const StoreRequest, &.{.{ .role = "r", .label = "//:root-store" }}), try requests(&t.ctx, relative_root, "stores"));
}

test "requests name the entry, role or label that is wrong" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "nolabel", "attribute 'stores' entries must be ROLE=LABEL, got 'nolabel'" },
        .{ "Go=:fixture-single-store", "attribute 'stores': role 'Go' must be a lowercase letter, then [a-z0-9_]" },
        .{ "=:fixture-single-store", "attribute 'stores': role '' must be a lowercase letter, then [a-z0-9_]" },
        .{ "go-mods=:fixture-single-store", "attribute 'stores': role 'go-mods' must be a lowercase letter, then [a-z0-9_]" },
        .{ "go=fixture-single-store", "attribute 'stores': label 'fixture-single-store' must be //<package>:<name> or :<name>" },
        .{ "go=", "attribute 'stores': label '' must be //<package>:<name> or :<name>" },
        .{ "go=:", "attribute 'stores': label ':' must be //<package>:<name> or :<name>" },
        .{ "go=//libs/zig/plugin-go", "attribute 'stores': label '//libs/zig/plugin-go' must be //<package>:<name> or :<name>" },
        .{ "go=//libs/x:", "attribute 'stores': label '//libs/x:' must be //<package>:<name> or :<name>" },
        .{ "go=:other-store", "attribute 'stores': //libs/zig/plugin-go:other-store is not in this target's deps; add it to deps" },
        .{ "go=//libs/zig/plugin-go:files", "attribute 'stores': //libs/zig/plugin-go:files defines no store (it has no StoreInfo provider)" },
        .{ "go=:broken", "dep //libs/zig/plugin-go:broken has a malformed StoreInfo provider" },
    };
    for (cases) |case| {
        const in = try t.withAttrs(consumer, &.{.{ "stores", testing.str(case[0]) }});
        try std.testing.expectError(error.RuleFailed, requests(&t.ctx, in, "stores"));
        try std.testing.expectEqualStrings(case[1], t.ctx.message);
    }
    const twice = try t.withAttrs(consumer, &.{.{ "stores", try t.strs(&.{ "go=:fixture-single-store", "go=//:root-store" }) }});
    try std.testing.expectError(error.RuleFailed, requests(&t.ctx, twice, "stores"));
    try std.testing.expectEqualStrings("attribute 'stores' names role 'go' twice", t.ctx.message);
    const not_strings = try t.withAttrs(consumer, &.{.{ "stores", .{ .bool = true } }});
    try std.testing.expectError(error.RuleFailed, requests(&t.ctx, not_strings, "stores"));
    try std.testing.expectEqualStrings("attribute 'stores' must be a string or a list of strings", t.ctx.message);
}
