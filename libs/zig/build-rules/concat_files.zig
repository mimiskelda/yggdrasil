const std = @import("std");
const sr = @import("sindri_rule");
const target = sr.target;

pub const declared_providers = .{"DefaultInfo"};

const script =
    \\out="$1"
    \\shift
    \\cat "$@" > "$out"
;

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const out_raw = sr.attr.strictString(input, "out") catch |err| switch (err) {
        error.Absent => try ctx.print("{s}.concat", .{input.name}),
        error.NotAString => return ctx.fail("attribute 'out' must be a string", .{}),
    };
    const out_path = try target.qualify(ctx, input, out_raw);
    const outputs = try ctx.list([]const u8, &.{out_path});
    return .{
        .depsets = try ctx.list(sr.DepsetDecl, &.{ try target.inputsDepset(ctx, input), .{ .generated = outputs } }),
        .actions = try ctx.list(sr.Action, &.{.{
            .argv = try ctx.concat([]const u8, &.{ &.{ "/bin/sh", "-c", script, "--", out_path }, try target.inputExecPaths(ctx, input) }),
            .env = &.{.{ .key = "PATH", .value = "/usr/bin:/bin" }},
            .outputs = outputs,
        }}),
        .providers = try ctx.list(sr.Provider, &.{.{ .name = "DefaultInfo", .fields = try ctx.list(sr.ProviderField, &.{
            .{ .key = "files", .value = .{ .depset = 1 } },
            .{ .key = "output", .value = .{ .string = out_path } },
        }) }}),
    };
}

const testing = sr.testing;

fn filesDep(comptime label: []const u8, comptime id: u64) sr.Dep {
    return .{ .label = label, .providers = &.{.{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = id } }} }} };
}

const bundle: sr.Input = .{
    .pkg = "docs",
    .name = "bundle",
    .srcs = &.{ "z.md", "a.md" },
    .src_artifact_ids = &.{ 30, 31 },
    .deps = &.{ filesDep("//x:x", 8), .{ .label = "//y:y" }, filesDep("//w:w", 2) },
    .depset_files = &.{
        .{ .key = 2, .value = &.{ "w/1.md", "docs/a.md", "x/1.md" } },
        .{ .key = 8, .value = &.{ "x/1.md", "x/2.md" } },
    },
};

test "concatenates the deps' files, then the srcs, each once, into <name>.concat" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), bundle);
    try std.testing.expectEqual(@as(usize, 1), out.actions.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", "out=\"$1\"\nshift\ncat \"$@\" > \"$out\"", "--", "docs/bundle.concat", "x/1.md", "x/2.md", "w/1.md", "docs/a.md", "docs/z.md" }), out.actions[0].argv);
    try std.testing.expectEqualDeep(@as([]const sr.DepsetDecl, &.{ .{ .direct = &.{ 30, 31 }, .transitive = &.{ 8, 2 } }, .{ .generated = &.{"docs/bundle.concat"} } }), out.depsets);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"docs/bundle.concat"}), out.actions[0].outputs);
    try std.testing.expectEqualDeep(@as([]const sr.Provider, &.{.{ .name = "DefaultInfo", .fields = &.{ .{ .key = "files", .value = .{ .depset = 1 } }, .{ .key = "output", .value = .{ .string = "docs/bundle.concat" } } } }}), out.providers);
}

test "out names the output inside the package and must be a string" {
    var t = testing.Fixture.init();
    defer t.deinit();
    for ([_][]const u8{ "docs/all.md", "all.md" }) |out| {
        const result = try t.run(@This(), try t.withAttrs(bundle, &.{.{ "out", testing.str(out) }}));
        try std.testing.expectEqualDeep(@as([]const []const u8, &.{"docs/all.md"}), result.actions[0].outputs);
    }
    var root_pkg = bundle;
    root_pkg.pkg = "";
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"bundle.concat"}), (try t.run(@This(), root_pkg)).actions[0].outputs);
    try t.expectFailure(@This(), try t.withAttrs(bundle, &.{.{ "out", try t.strs(&.{"a"}) }}), "attribute 'out' must be a string");
}

test "the output path is an argument, never part of the script" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), try t.withAttrs(bundle, &.{.{ "out", testing.str("a \"$(b)`c`.md") }}));
    const argv = out.actions[0].argv;
    try std.testing.expectEqualStrings("docs/a \"$(b)`c`.md", argv[4]);
    try std.testing.expectEqualStrings(argv[4], out.actions[0].outputs[0]);
    try std.testing.expect(std.mem.indexOf(u8, argv[2], "docs/") == null);
}
