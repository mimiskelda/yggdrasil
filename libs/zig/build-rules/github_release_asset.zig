const std = @import("std");
const sr = @import("sindri_rule");
const target = sr.target;
const release = sr.release;

pub const declared_providers = .{ "DefaultInfo", "PublishInfo", "ReleaseAssetInfo" };

pub const script_lines = sr.action.scriptLines(
    \\set -eu
    \\cd "$SINDRI_WORKSPACE_ROOT"
    \\LABEL=$1 ASSET=$2 VERSION_FILE=$3
    \\shift 3
    \\fail() { printf '%s: %s\n' "$LABEL" "$1" >&2; exit 1; }
    \\TAG= VERSION= CLOBBER= DRY_RUN=${SINDRI_DRY_RUN:-}
    \\while [ $# -gt 0 ]; do
    \\  case "$1" in
    \\    --tag|--version) [ $# -ge 2 ] || fail "$1 needs a value"; if [ "$1" = --tag ]; then TAG=$2; else VERSION=$2; fi; shift 2 ;;
    \\    --clobber) CLOBBER=--clobber; shift ;;
    \\    --dry-run) DRY_RUN=1; shift ;;
    \\    *) fail "unknown argument '$1' (expected --tag, --version, --clobber or --dry-run)" ;;
    \\  esac
    \\done
    \\[ -n "$TAG" ] || fail "--tag is required: the release to upload to"
    \\case "$TAG" in -*|.*|*[!A-Za-z0-9._+-]*) fail "unsafe release tag '$TAG'" ;; esac
    \\if [ -n "$VERSION" ]; then
    \\  case "$VERSION" in [0-9]*.[0-9]*.[0-9]*) ;; *) fail "--version '$VERSION' is not a semantic version" ;; esac
    \\  case "$VERSION" in *[!A-Za-z0-9.+-]*) fail "--version '$VERSION' is not a semantic version" ;; esac
    \\  case "$TAG" in *"-v$VERSION") ;; *) fail "release tag $TAG does not match version $VERSION" ;; esac
    \\fi
    \\if [ -n "$VERSION_FILE" ]; then
    \\  [ -s "$VERSION_FILE" ] || fail "$VERSION_FILE is missing or empty"
    \\  ASSET_VERSION=$(cat "$VERSION_FILE")
    \\  [ -n "$VERSION" ] || fail "--version is required: $ASSET is version $ASSET_VERSION"
    \\  [ "$VERSION" = "$ASSET_VERSION" ] || fail "$ASSET is version $ASSET_VERSION, not $VERSION; refusing to upload an ambiguous version"
    \\fi
    \\NAME=${ASSET##*/}
    \\[ -f "$ASSET" ] && [ -s "$ASSET" ] || fail "$ASSET is missing or empty"
    \\[ -f "$ASSET.sha256" ] || fail "$ASSET.sha256 is missing"
    \\read -r WANT FILE <"$ASSET.sha256" || fail "$ASSET.sha256 is empty"
    \\[ "$FILE" = "$NAME" ] || fail "$ASSET.sha256 names '$FILE', not $NAME"
    \\if command -v sha256sum >/dev/null 2>&1; then SUM=$(sha256sum "$ASSET"); else SUM=$(shasum -a 256 "$ASSET"); fi
    \\SUM=${SUM%% *}
    \\[ "$SUM" = "$WANT" ] || fail "$ASSET has sha256 $SUM, but $ASSET.sha256 says $WANT"
    \\if [ "$DRY_RUN" = 1 ]; then
    \\  printf '%s: dry run: would upload %s and %s.sha256 (sha256 %s) to release %s\n' "$LABEL" "$ASSET" "$ASSET" "$SUM" "$TAG"
    \\  exit 0
    \\fi
    \\command -v gh >/dev/null 2>&1 || fail "gh is not on PATH"
    \\gh release view "$TAG" --json tagName >/dev/null || fail "release $TAG does not exist; create it before uploading"
    \\gh release upload "$TAG" "$ASSET" "$ASSET.sha256" ${CLOBBER:+"$CLOBBER"}
    \\LISTED=$(gh release view "$TAG" --json assets --jq '.assets[].name')
    \\for N in "$NAME" "$NAME.sha256"; do
    \\  printf '%s\n' "$LISTED" | grep -Fxq -- "$N" || fail "$N is not on release $TAG after the upload"
    \\done
    \\printf '%s: uploaded %s and %s.sha256 (sha256 %s) to release %s\n' "$LABEL" "$NAME" "$NAME" "$SUM" "$TAG"
);

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const info = try release.fromDeps(ctx, input);
    if (input.deps.len != 1 or anyPublishes(input.deps)) {
        return ctx.fail("deps must be exactly one release_asset target: other deps would run before the upload", .{});
    }
    const script = try std.mem.join(ctx.arena, "\n", script_lines);
    const out = try target.runTarget(ctx, input, .{
        .entrypoint = try ctx.list([]const u8, &.{ "/bin/sh", "-c", script, "--", input.label, info.path, info.version_file }),
        .pass_through_env = &.{ "PATH", "HOME", "TMPDIR", "GH_TOKEN", "GITHUB_TOKEN", "GH_REPO", "GH_HOST" },
    });
    return release.addProvider(ctx, try target.withMarker(ctx, out, "PublishInfo"), info);
}

fn anyPublishes(deps: []const sr.Dep) bool {
    for (deps) |dep| if (target.provider(dep, "PublishInfo") != null) return true;
    return false;
}

const testing = sr.testing;

const staged: release.AssetInfo = .{ .path = "dist/release-assets/regent-linux-x64", .version_file = "dist/release-assets/regent-linux-x64.version" };

const staged_provider: sr.Provider = .{ .name = "ReleaseAssetInfo", .fields = &.{
    .{ .key = "path", .value = .{ .string = staged.path } },
    .{ .key = "version_file", .value = .{ .string = staged.version_file } },
} };

fn defaultInfo(comptime id: u64) sr.Provider {
    return comptime .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = id } }} };
}

const upload: sr.Input = .{
    .label = "//apps/regent:release-upload",
    .pkg = "apps/regent",
    .deps = &.{.{ .label = "//apps/regent:release-asset", .providers = &.{ defaultInfo(4), staged_provider } }},
};

test "uploads the staged asset from the workspace, re-exporting its provider" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), upload);
    try std.testing.expectEqualDeep(@as([]const sr.DepsetDecl, &.{.{ .transitive = &.{4} }}), out.depsets);
    try std.testing.expectEqual(@as(usize, 0), out.actions.len);
    const spec = out.run_spec.?;
    const script = try std.mem.join(t.ctx.arena, "\n", script_lines);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "/bin/sh", "-c", script, "--", "//apps/regent:release-upload", staged.path, staged.version_file }), spec.entrypoint);
    try std.testing.expect(sr.contains(spec.pass_through_env, "GH_TOKEN"));
    try std.testing.expectEqual(@as(usize, 0), spec.toolchains.len);
    try std.testing.expectEqualDeep(@as([]const sr.Provider, &.{ defaultInfo(0), .{ .name = "PublishInfo" }, staged_provider }), out.providers);
}

test "never creates, edits or deletes a release" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const script = (try t.run(@This(), upload)).run_spec.?.entrypoint[2];
    for ([_][]const u8{ "release create", "release edit", "release delete" }) |s| try std.testing.expect(std.mem.indexOf(u8, script, s) == null);
}

test "refuses deps other than one release_asset target" {
    var t = testing.Fixture.init();
    defer t.deinit();
    var none = upload;
    none.deps = &.{};
    try t.expectFailure(@This(), none, "deps must include a release_asset target (it provides ReleaseAssetInfo)");
    const refused = "deps must be exactly one release_asset target: other deps would run before the upload";
    const extra: sr.Dep = .{ .label = "//apps/regent:deploy", .providers = &.{ defaultInfo(5), .{ .name = "PublishInfo" } } };
    const chained: sr.Dep = .{ .label = "//apps/regent:other-upload", .providers = &.{ defaultInfo(5), .{ .name = "PublishInfo" }, staged_provider } };
    var with_extra = upload;
    with_extra.deps = &.{ upload.deps[0], extra };
    try t.expectFailure(@This(), with_extra, refused);
    var with_chained = upload;
    with_chained.deps = &.{chained};
    try t.expectFailure(@This(), with_chained, refused);
}
