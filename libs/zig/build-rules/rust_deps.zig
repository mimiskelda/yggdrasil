const std = @import("std");
const sr = @import("sindri_rule");
const rust = sr.rust;
const Step = sr.action.Step;

pub const declared_providers = .{ "DefaultInfo", "RustDepsInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const mode = try depsMode(ctx, input);
    const triples = try depsTargets(ctx, input, mode);
    const manifests = try sr.toolchain.srcArgs(ctx, input);
    for (manifests) |m| {
        if (!std.mem.endsWith(u8, m, "Cargo.toml") or std.mem.indexOfScalar(u8, m, ' ') != null) {
            return ctx.fail("attribute 'srcs' must name only workspace crates' Cargo.toml files, got '{s}'", .{m});
        }
    }
    const runtime = try rust.zigCcRuntime(ctx, input);
    const archive = try sr.target.qualify(ctx, input, try ctx.print("{s}.tar.xz", .{input.name}));
    var a = try sr.action.Action.init(0).steps(ctx, try rust.prelude(ctx, .host, runtime));
    a = try a.steps(ctx, try rust.depsSteps(ctx, mode, triples, manifests, archive));
    a = try a.toolchains(ctx, &rust.toolchains);
    a = try a.stores(ctx, try rust.stores(ctx, input));
    const action = try a.build(ctx);
    return .{
        .depsets = try ctx.list(sr.DepsetDecl, &.{ try sr.target.inputsDepset(ctx, input), .{ .generated = action.outputs } }),
        .actions = try ctx.list(sr.Action, &.{action}),
        .providers = try ctx.list(sr.Provider, &.{ try sr.target.defaultInfo(ctx, 1), try rust.depsProvider(ctx, .{ .archive = archive, .mode = mode }) }),
    };
}

fn depsMode(ctx: *sr.Context, input: sr.Input) sr.Error!rust.DepsMode {
    const mode = try sr.attr.requiredString(ctx, input, "mode");
    if (std.mem.eql(u8, mode, "test")) return .@"test";
    if (std.mem.eql(u8, mode, "clippy")) return .clippy;
    if (std.mem.eql(u8, mode, "build")) {
        const profile = sr.attr.stringOr(input, "profile", "release");
        if (profile.len == 0) return ctx.fail("attribute 'profile' must not be empty", .{});
        return .{ .build = profile };
    }
    return ctx.fail("attribute 'mode' must be test, clippy or build, got '{s}'", .{mode});
}

fn depsTargets(ctx: *sr.Context, input: sr.Input, mode: rust.DepsMode) sr.Error![]const rust.CargoTarget {
    if (mode != .build) {
        if (sr.attr.has(input, "targets") or sr.attr.has(input, "profile")) return ctx.fail("attributes 'targets' and 'profile' apply to mode build only", .{});
        return ctx.list(rust.CargoTarget, &.{.host});
    }
    const names = try sr.attr.optionalStringList(ctx, input, "targets");
    if (names.len == 0) return ctx.list(rust.CargoTarget, &.{.host});
    const out = try ctx.arena.alloc(rust.CargoTarget, names.len);
    for (names, out) |name, *o| o.* = try targetOf(ctx, name);
    return out;
}

fn targetOf(ctx: *sr.Context, name: []const u8) sr.Error!rust.CargoTarget {
    if (std.mem.eql(u8, name, "host")) return .host;
    for (rust.cargo_targets) |t| if (std.mem.eql(u8, t.rust, name)) return .{ .triple = name };
    var names: [rust.cargo_targets.len][]const u8 = undefined;
    for (rust.cargo_targets, &names) |t, *n| n.* = t.rust;
    return ctx.fail("attribute 'targets' must name host or {s}, got '{s}'", .{ try std.mem.join(ctx.arena, ", ", &names), name });
}

const testing = sr.testing;

fn depsInput(t: *testing.Fixture, attrs: []const struct { []const u8, sr.Value }) !sr.Input {
    return t.withAttrs(.{ .name = "cargo-deps-release", .srcs = &.{ "libs/rust/a/Cargo.toml", "libs/rust/b/Cargo.toml" }, .src_artifact_ids = &.{ 4, 5 }, .deps = try t.ctx.list(sr.Dep, &.{ try rust.workspaceDep(&t.ctx, "//:cargo-workspace", 3), try rust.runtimeDep(&t.ctx) }) }, attrs);
}

test "builds the dependencies of the manifests for each target into one archive" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const ctx = &t.ctx;
    const out = try t.run(@This(), try depsInput(&t, &.{ .{ "mode", testing.str("build") }, .{ "targets", try t.strs(&.{ "host", "aarch64-unknown-linux-gnu" }) } }));
    try std.testing.expectEqual(@as(?sr.RunSpec, null), out.run_spec);
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    const a = out.actions[0];
    const steps = try ctx.concat(Step, &.{
        try rust.prelude(ctx, .host, "zig-cc-runtime"),
        try rust.depsSteps(ctx, .{ .build = "release" }, &.{ .host, .{ .triple = "aarch64-unknown-linux-gnu" } }, &.{ "libs/rust/a/Cargo.toml", "libs/rust/b/Cargo.toml" }, "cargo-deps-release.tar.xz"),
    });
    try std.testing.expectEqualDeep(try sr.action.render(ctx, steps, .sandbox), a.argv);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"cargo-deps-release.tar.xz"}), a.outputs);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "rust", "zig" }), a.toolchains);
    try std.testing.expectEqualDeep(@as([]const sr.StoreRequest, &.{.{ .role = "cargo_crates", .label = "//:cargo-workspace" }}), a.stores);
    const info = out.providers[1];
    try std.testing.expectEqualDeep(try rust.depsProvider(ctx, .{ .archive = "cargo-deps-release.tar.xz", .mode = .{ .build = "release" } }), info);
    const consumer: sr.Input = .{ .deps = &.{.{ .label = "//:cargo-deps-release", .providers = &.{ try sr.target.defaultInfo(ctx, 1), info } }} };
    try std.testing.expectEqualStrings("cargo-deps-release.tar.xz", (try rust.cargoDeps(ctx, consumer, .{ .build = "release" })).?);
}

test "names the attribute it rejects" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try t.expectFailure(@This(), try depsInput(&t, &.{}), "missing required string attribute 'mode'");
    try t.expectFailure(@This(), try depsInput(&t, &.{.{ "mode", testing.str("check") }}), "attribute 'mode' must be test, clippy or build, got 'check'");
    try t.expectFailure(@This(), try depsInput(&t, &.{ .{ "mode", testing.str("test") }, .{ "targets", try t.strs(&.{"host"}) } }), "attributes 'targets' and 'profile' apply to mode build only");
    try t.expectFailure(@This(), try depsInput(&t, &.{ .{ "mode", testing.str("build") }, .{ "targets", try t.strs(&.{"x86_64-unknown-linux-musl"}) } }), "attribute 'targets' must name host or x86_64-unknown-linux-gnu, aarch64-unknown-linux-gnu, x86_64-apple-darwin, aarch64-apple-darwin, got 'x86_64-unknown-linux-musl'");
    var lib = try depsInput(&t, &.{.{ "mode", testing.str("test") }});
    lib.srcs = &.{"libs/rust/a/src/lib.rs"};
    try t.expectFailure(@This(), lib, "attribute 'srcs' must name only workspace crates' Cargo.toml files, got 'libs/rust/a/src/lib.rs'");
}
