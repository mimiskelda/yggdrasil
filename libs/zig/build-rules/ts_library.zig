const std = @import("std");
const sr = @import("sindri_rule");

pub const declared_providers = .{"DefaultInfo"};

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    return sr.target.sourceGroup(ctx, input);
}

const testing = sr.testing;

test "groups the sources and the dependencies' files" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), .{
        .pkg = "libs/ts/result",
        .srcs = &.{"src/index.ts"},
        .src_artifact_ids = &.{3},
        .deps = &.{.{ .label = "//libs/ts/a:a", .providers = &.{.{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 5 } }} }} }},
    });
    try std.testing.expectEqualStrings(
        \\{"depsets":[{"direct":[3],"generated":[],"transitive":[5]}],"actions":[],"run_spec":null,"providers":[{"name":"DefaultInfo","fields":[{"key":"files","value":{"type":"depset","value":0}}]}],"externals":[]}
    , try t.encode(out));
}
