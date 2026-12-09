const std = @import("std");
const sr = @import("sindri_rule");
const attr = sr.attr;
const buf = sr.buf;
const target = sr.target;
const Step = sr.action.Step;

pub const declared_providers = .{ "DefaultInfo", "CheckInfo" };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const steps = try breakingSteps(ctx, input);
    return target.asCheck(ctx, try target.runTarget(ctx, input, .{
        .entrypoint = try sr.action.render(ctx, steps, .workspace),
        .pass_through_env = &(buf.pass_through_env ++ .{"GITHUB_BASE_REF"}),
        .toolchains = &buf.toolchains,
    }));
}

fn breakingSteps(ctx: *sr.Context, input: sr.Input) sr.Error![]const Step {
    const paths = try attr.optionalStringList(ctx, input, "paths");
    return ctx.list(Step, &.{.{ .script = .{ .lines = script_lines, .vars = try ctx.list(sr.action.ScriptVar, &.{
        .{ .name = "MODULE", .value = .{ .lit = input.pkg } },
        .{ .name = "PATHS", .value = .{ .lit = try std.mem.join(ctx.arena, " ", paths) } },
    }) } }});
}

pub const script_lines = sr.action.scriptLines(
    \\AGAINST="origin/${GITHUB_BASE_REF:-main}"
    \\while [ "$#" -gt 0 ]; do
    \\  case "$1" in
    \\    --against) [ "$#" -ge 2 ] || { echo "buf_breaking: --against needs a Git ref" >&2; exit 2; }; AGAINST="$2"; shift 2 ;;
    \\    --against=*) AGAINST="${1#--against=}"; shift ;;
    \\    *) echo "buf_breaking: unknown argument $1 (expected --against <ref>)" >&2; exit 2 ;;
    \\  esac
    \\done
    \\if ! git rev-parse --verify --quiet "$AGAINST^{commit}" >/dev/null; then
    \\  echo "buf_breaking: unknown Git ref $AGAINST; fetch it first (for example \`git fetch --depth=1 origin main\`)" >&2
    \\  exit 1
    \\fi
    \\BASE="$(git merge-base HEAD "$AGAINST" 2>/dev/null || git rev-parse "$AGAINST^{commit}")"
    \\if ! git ls-tree -r --name-only "$BASE" -- "$MODULE" | grep -q '\.proto$'; then
    \\  AT="$AGAINST"
    \\  [ "$BASE" = "$(git rev-parse "$AGAINST^{commit}")" ] || AT="the merge-base of HEAD and $AGAINST"
    \\  echo "$MODULE/ has no .proto files at $AT; nothing to compare, skipping buf breaking."
    \\  exit 0
    \\fi
    \\BASELINE="$(mktemp -d)"
    \\trap 'rm -rf "$BASELINE"' EXIT
    \\ARCHIVED=""
    \\for p in buf.yaml "$MODULE"; do
    \\  if git cat-file -e "$BASE:$p" 2>/dev/null; then ARCHIVED="$ARCHIVED $p"; fi
    \\done
    \\git archive --format=tar "$BASE" -- $ARCHIVED | tar -x -C "$BASELINE"
    \\buf build --output "$BASELINE/current.binpb"
    \\(cd "$BASELINE" && buf build --output previous.binpb)
    \\set --
    \\for p in $PATHS; do set -- "$@" --path "$p"; done
    \\buf breaking "$BASELINE/current.binpb" --against "$BASELINE/previous.binpb" "$@"
);

const testing = sr.testing;

fn expectEntrypoint(t: *testing.Fixture, input: sr.Input, vars: []const []const u8) !void {
    const out = try t.run(@This(), input);
    const spec = out.run_spec.?;
    const script = try std.mem.join(t.ctx.arena, "\n", try std.mem.concat(t.ctx.arena, []const u8, &.{ &.{ "set -eu", "cd \"$SINDRI_WORKSPACE_ROOT\"" }, vars, script_lines }));
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", script, "--" }), spec.entrypoint);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"buf"}), spec.toolchains);
    try std.testing.expect(sr.contains(spec.pass_through_env, "GITHUB_BASE_REF"));
}

test "runs the script from the workspace root with the module and the paths as variables" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try expectEntrypoint(&t, .{ .pkg = "proto" }, &.{ "MODULE='proto'", "PATHS=''" });
    try expectEntrypoint(&t, try t.withAttrs(.{ .pkg = "proto" }, &.{.{ "paths", try t.strs(&.{ "acme", "shop" }) }}), &.{ "MODULE='proto'", "PATHS='acme shop'" });
}

test "is a check" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), .{ .pkg = "proto" });
    try std.testing.expectEqual(@as(usize, 2), out.providers.len);
    try std.testing.expectEqualStrings("DefaultInfo", out.providers[0].name);
    try std.testing.expectEqualStrings("CheckInfo", out.providers[1].name);
}
