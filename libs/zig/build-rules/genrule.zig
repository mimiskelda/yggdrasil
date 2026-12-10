const std = @import("std");
const sr = @import("sindri_rule");
const attr = sr.attr;
const target = sr.target;

pub const declared_providers = .{"DefaultInfo"};

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const cmd = attr.strictString(input, "cmd") catch |err| return switch (err) {
        error.Absent => ctx.fail("missing required attribute 'cmd'", .{}),
        error.NotAString => ctx.fail("attribute 'cmd' must be a string", .{}),
    };
    const outs_key = if (attr.has(input, "outs")) "outs" else if (attr.has(input, "out")) "out" else return ctx.fail("missing required attribute 'outs' (or 'out')", .{});
    const raw_outs = try attr.stringList(ctx, input, outs_key);
    const outs = try ctx.arena.alloc([]const u8, raw_outs.len);
    for (raw_outs, outs) |o, *q| q.* = try target.qualify(ctx, input, o);
    const env = try overrideEnv(ctx, &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }}, try attr.optionalStringList(ctx, input, "env"));
    const toolchains = try attr.optionalStringList(ctx, input, "toolchains");
    const stores = try sr.store.requests(ctx, input, "stores");
    return .{
        .depsets = try ctx.list(sr.DepsetDecl, &.{ try target.inputsDepset(ctx, input), .{ .generated = outs } }),
        .actions = try ctx.list(sr.Action, &.{.{
            .argv = try ctx.list([]const u8, &.{ "/bin/sh", "-c", cmd }),
            .env = env,
            .outputs = outs,
            .toolchains = toolchains,
            .stores = stores,
        }}),
        .providers = try ctx.list(sr.Provider, &.{.{ .name = "DefaultInfo", .fields = try ctx.list(sr.ProviderField, &.{
            .{ .key = "files", .value = .{ .depset = 1 } },
            .{ .key = "outputs", .value = .{ .string_list = outs } },
        }) }}),
    };
}

fn overrideEnv(ctx: *sr.Context, base: []const sr.EnvVar, entries: []const []const u8) sr.Error![]const sr.EnvVar {
    var env: std.ArrayList(sr.EnvVar) = .empty;
    try env.appendSlice(ctx.arena, base);
    for (entries) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return ctx.fail("attribute 'env' entries must be KEY=VALUE, got '{s}'", .{entry});
        const kv: sr.EnvVar = .{ .key = entry[0..eq], .value = entry[eq + 1 ..] };
        for (env.items) |*e| {
            if (std.mem.eql(u8, e.key, kv.key)) {
                e.* = kv;
                break;
            }
        } else try env.append(ctx.arena, kv);
    }
    return env.items;
}

const testing = sr.testing;

const gen: sr.Input = .{
    .pkg = "pkg",
    .srcs = &.{"in.txt"},
    .src_artifact_ids = &.{21},
    .deps = &.{.{ .label = "//d:d", .providers = &.{.{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 4 } }} }} }},
};

test "runs cmd with /bin/sh in the sandbox and declares the outputs in the package" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try t.withAttrs(gen, &.{
        .{ "cmd", testing.str("cp pkg/in.txt pkg/out.txt") },
        .{ "outs", try t.strs(&.{ "out.txt", "pkg/b.txt" }) },
    }));
    const outs: []const []const u8 = &.{ "pkg/out.txt", "pkg/b.txt" };
    try std.testing.expectEqualDeep(sr.Output{
        .depsets = &.{ .{ .direct = &.{21}, .transitive = &.{4} }, .{ .generated = outs } },
        .actions = &.{.{ .argv = &.{ "/bin/sh", "-c", "cp pkg/in.txt pkg/out.txt" }, .env = &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }}, .outputs = outs }},
        .providers = &.{.{ .name = "DefaultInfo", .fields = &.{ .{ .key = "files", .value = .{ .depset = 1 } }, .{ .key = "outputs", .value = .{ .string_list = outs } } } }},
    }, out);
    try std.testing.expectEqualStrings(
        \\{"depsets":[{"direct":[21],"generated":[],"transitive":[4]},{"direct":[],"generated":["pkg/out.txt","pkg/b.txt"],"transitive":[]}],"actions":[{"argv":["/bin/sh","-c","cp pkg/in.txt pkg/out.txt"],"env":[{"key":"PATH","value":"/usr/bin:/bin"}],"input_depset":0,"outputs":["pkg/out.txt","pkg/b.txt"],"platform_properties":[],"toolchains":[]}],"run_spec":null,"providers":[{"name":"DefaultInfo","fields":[{"key":"files","value":{"type":"depset","value":1}},{"key":"outputs","value":{"type":"string_list","value":["pkg/out.txt","pkg/b.txt"]}}]}],"externals":[]}
    , try t.encode(out));
}

test "outs wins over out, env entries override by key in order, toolchains pass through" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try t.withAttrs(gen, &.{
        .{ "cmd", testing.str("x") },
        .{ "out", testing.str("ignored") },
        .{ "outs", testing.str("used") },
        .{ "env", try t.strs(&.{ "FOO=a=b", "PATH=/opt/bin", "0123456789abcdef_A=1", "0123456789abcdef_B=2", "FOO=c" }) },
        .{ "toolchains", try t.strs(&.{ "bun", "zig" }) },
    }));
    const action = out.actions[0];
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"pkg/used"}), action.outputs);
    try std.testing.expectEqualDeep(@as([]const sr.EnvVar, &.{
        .{ .key = "PATH", .value = "/opt/bin" },
        .{ .key = "FOO", .value = "c" },
        .{ .key = "0123456789abcdef_A", .value = "1" },
        .{ .key = "0123456789abcdef_B", .value = "2" },
    }), action.env);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "bun", "zig" }), action.toolchains);
    const single = try t.run(@This(), try t.withAttrs(gen, &.{ .{ "cmd", testing.str("x") }, .{ "out", testing.str("o") }, .{ "toolchains", testing.str("bun") } }));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"bun"}), single.actions[0].toolchains);
}

const store_dep: sr.Dep = .{ .label = "//pkg:lock-store", .providers = &.{
    .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 6 } }} },
    .{ .name = "StoreInfo", .fields = &.{ .{ .key = "label", .value = .{ .string = "//pkg:lock-store" } }, .{ .key = "plugin", .value = .{ .string = "go" } } } },
} };

test "stores requests the stores of deps under their roles" {
    var t = testing.Fixture.init();
    defer t.deinit();
    var with_store = gen;
    with_store.deps = &.{ gen.deps[0], store_dep };
    const out = try t.run(@This(), try t.withAttrs(with_store, &.{
        .{ "cmd", testing.str("ls \"$SINDRI_TOOLCHAIN_GO_FIXTURE\" > pkg/o") },
        .{ "outs", testing.str("o") },
        .{ "stores", testing.str("go_fixture=:lock-store") },
    }));
    try std.testing.expectEqualStrings(
        \\{"depsets":[{"direct":[21],"generated":[],"transitive":[4,6]},{"direct":[],"generated":["pkg/o"],"transitive":[]}],"actions":[{"argv":["/bin/sh","-c","ls \"$SINDRI_TOOLCHAIN_GO_FIXTURE\" > pkg/o"],"env":[{"key":"PATH","value":"/usr/bin:/bin"}],"input_depset":0,"outputs":["pkg/o"],"platform_properties":[],"toolchains":[],"stores":[{"role":"go_fixture","label":"//pkg:lock-store"}]}],"run_spec":null,"providers":[{"name":"DefaultInfo","fields":[{"key":"files","value":{"type":"depset","value":1}},{"key":"outputs","value":{"type":"string_list","value":["pkg/o"]}}]}],"externals":[]}
    , try t.encode(out));
    try t.expectFailure(@This(), try t.withAttrs(gen, &.{ .{ "cmd", testing.str("x") }, .{ "outs", testing.str("o") }, .{ "stores", testing.str("go_fixture=:lock-store") } }), "attribute 'stores': //pkg:lock-store is not in this target's deps; add it to deps");
}

test "names the attribute that is missing or malformed" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), gen, "missing required attribute 'cmd'");
    try t.expectFailure(@This(), try t.withAttrs(gen, &.{ .{ "cmd", try t.strs(&.{"x"}) }, .{ "outs", testing.str("o") } }), "attribute 'cmd' must be a string");
    try t.expectFailure(@This(), try t.withAttrs(gen, &.{.{ "cmd", testing.str("x") }}), "missing required attribute 'outs' (or 'out')");
    try t.expectFailure(@This(), try t.withAttrs(gen, &.{ .{ "cmd", testing.str("x") }, .{ "outs", try t.array(&.{testing.num("1")}) } }), "attribute 'outs' must be a string or a list of strings");
    try t.expectFailure(@This(), try t.withAttrs(gen, &.{ .{ "cmd", testing.str("x") }, .{ "outs", testing.str("o") }, .{ "env", testing.str("NOEQUALS") } }), "attribute 'env' entries must be KEY=VALUE, got 'NOEQUALS'");
    try t.expectFailure(@This(), try t.withAttrs(gen, &.{ .{ "cmd", testing.str("x") }, .{ "outs", testing.str("o") }, .{ "toolchains", .{ .bool = true } } }), "attribute 'toolchains' must be a string or a list of strings");
}
