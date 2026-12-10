const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{"DefaultInfo"};

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return sr.target.sourceGroup(ctx, input);
}

const testing = sr.testing;

test "groups the root workspace files and the dependencies' files without actions" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), .{
        .pkg = "",
        .srcs = &.{ "Cargo.toml", "Cargo.lock", "rustfmt.toml" },
        .src_artifact_ids = &.{ 3, 4, 5 },
        .deps = &.{.{ .label = "//:clippy-config", .providers = &.{.{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 7 } }} }} }},
    });
    try std.testing.expectEqualStrings(
        \\{"depsets":[{"direct":[3,4,5],"generated":[],"transitive":[7]}],"actions":[],"run_spec":null,"providers":[{"name":"DefaultInfo","fields":[{"key":"files","value":{"type":"depset","value":0}}]}],"externals":[]}
    , try t.encode(out));
}
