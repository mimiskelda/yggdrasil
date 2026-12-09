const std = @import("std");
const sr = @import("sindri_rule");
const attr = sr.attr;
const target = sr.target;
const exec = sr.exec;
const release = sr.release;
const ScriptVar = sr.action.ScriptVar;
const Step = sr.action.Step;

pub const declared_providers = .{ "DefaultInfo", "ExecutableInfo", "ReleaseAssetInfo" };

pub const check_lines = sr.action.scriptLines(
    \\fail() { printf '%s: %s\n' "$LABEL" "$1" >&2; exit 1; }
    \\[ -f "$BIN" ] && [ -s "$BIN" ] || fail "$BIN is missing or empty"
    \\[ -x "$BIN" ] || fail "$BIN is not executable"
    \\hex() { od -An -v -j "$1" -N "$2" -tx1 "$BIN" | tr -d ' \n'; }
    \\swap() { printf '%s' "$1" | sed 's/../& /g' | awk '{ for (i = NF; i > 0; i--) printf "%s", $i }'; }
    \\word() { W=$(hex "$1" "$2"); [ "${#W}" -eq $(($2 * 2)) ] || fail "$BIN is truncated"; if [ "$3" = le ]; then swap "$W"; else printf '%s' "$W"; fi; }
    \\MAGIC=$(hex 0 4)
    \\case "$OS:$MAGIC" in
    \\  linux:7f454c46)
    \\    case "$(hex 5 1)" in 01) ORDER=le ;; 02) ORDER=be ;; *) fail "$BIN has an unknown ELF byte order" ;; esac
    \\    MACHINE=$(word 18 2 $ORDER)
    \\    [ "$MACHINE" = "$ELF_WANT" ] || fail "$BIN is an ELF executable for machine 0x$MACHINE, not $ARCH (0x$ELF_WANT)" ;;
    \\  darwin:cffaedfe|darwin:feedfacf)
    \\    if [ "$MAGIC" = cffaedfe ]; then ORDER=le; else ORDER=be; fi
    \\    CPU=$(word 4 4 $ORDER)
    \\    [ "$CPU" = "$MACHO_WANT" ] || fail "$BIN is a Mach-O executable for cputype 0x$CPU, not $ARCH (0x$MACHO_WANT)" ;;
    \\  darwin:cafebabe|darwin:bebafeca)
    \\    if [ "$MAGIC" = bebafeca ]; then ORDER=le; else ORDER=be; fi
    \\    N=$((0x$(word 4 4 $ORDER)))
    \\    [ "$N" -ge 1 ] && [ "$N" -le 64 ] || fail "$BIN is a universal binary with $N slices"
    \\    I=0 FOUND= SLICES=
    \\    while [ "$I" -lt "$N" ]; do
    \\      CPU=$(word $((8 + 20 * I)) 4 $ORDER)
    \\      SLICES="$SLICES 0x$CPU"
    \\      if [ "$CPU" = "$MACHO_WANT" ]; then FOUND=1; fi
    \\      I=$((I + 1))
    \\    done
    \\    [ -n "$FOUND" ] || fail "$BIN is a universal binary without an $ARCH slice (0x$MACHO_WANT; it has$SLICES)" ;;
    \\  *) fail "$BIN is not a $OS executable (magic $MAGIC)" ;;
    \\esac
    \\VERSION= VERSIONED=
);

pub const version_lines = sr.action.scriptLines(
    \\VERSION=$(bun -e 'const [f, k] = process.argv.slice(-2); const v = JSON.parse(require("fs").readFileSync(f, "utf8"))[k]; if (typeof v !== "string" || !v) process.exit(1); process.stdout.write(v);' "$VERSION_JSON" "$VERSION_FIELD") || fail "cannot read string field '$VERSION_FIELD' from $VERSION_JSON"
    \\VERSIONED=1
);

pub const stage_lines = sr.action.scriptLines(
    \\mkdir -p "$OUT"
    \\rm -f "$OUT/$ASSET" "$OUT/$ASSET.sha256" "$OUT/$ASSET.version"
    \\cp "$BIN" "$OUT/$ASSET"
    \\chmod 755 "$OUT/$ASSET"
    \\cd "$OUT"
    \\if command -v sha256sum >/dev/null 2>&1; then SUM=$(sha256sum "$ASSET"); else SUM=$(shasum -a 256 "$ASSET"); fi
    \\SUM=${SUM%% *}
    \\printf '%s  %s\n' "$SUM" "$ASSET" >"$ASSET.sha256"
    \\if [ -n "$VERSIONED" ]; then printf '%s\n' "$VERSION" >"$ASSET.version"; fi
    \\printf '%s: %s/%s sha256 %s%s\n' "$LABEL" "$OUT" "$ASSET" "$SUM" "${VERSION:+ version $VERSION}"
);

const Version = union(enum) {
    none,
    from_json: struct { file: []const u8, field: []const u8 },
};

const ArchCodes = struct { elf_machine: []const u8, macho_cputype: []const u8 };

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const info = try exec.fromDeps(ctx, input);
    const name = try safeWord(ctx, input, "asset_name");
    const os = try attr.requiredString(ctx, input, "os");
    if (!std.mem.eql(u8, os, "linux") and !std.mem.eql(u8, os, "darwin")) {
        return ctx.fail("attribute 'os' must be 'linux' or 'darwin', got '{s}'", .{os});
    }
    const arch = try attr.requiredString(ctx, input, "arch");
    const codes = try archCodes(ctx, arch);
    const out_dir = attr.stringOr(input, "out_dir", "dist/release-assets");
    if (!workspaceRelative(out_dir)) return ctx.fail("attribute 'out_dir' must be a workspace-relative path without '..'", .{});
    const asset = try ctx.print("{s}-{s}-{s}", .{ name, os, arch });
    const version = try versionFrom(ctx, input);
    const version_file = if (version == .none) "" else try ctx.print("{s}/{s}.version", .{ out_dir, asset });
    const toolchains: []const []const u8 = if (version == .none) &.{} else &.{"bun"};
    const vars = try ctx.list(ScriptVar, &.{
        .{ .name = "LABEL", .value = .{ .lit = input.label } },
        .{ .name = "BIN", .value = .{ .in = info.path } },
        .{ .name = "OUT", .value = .{ .lit = out_dir } },
        .{ .name = "ASSET", .value = .{ .lit = asset } },
        .{ .name = "OS", .value = .{ .lit = os } },
        .{ .name = "ARCH", .value = .{ .lit = arch } },
        .{ .name = "ELF_WANT", .value = .{ .lit = codes.elf_machine } },
        .{ .name = "MACHO_WANT", .value = .{ .lit = codes.macho_cputype } },
    });
    const version_steps: []const Step = switch (version) {
        .none => &.{},
        .from_json => |v| try ctx.list(Step, &.{.{ .script = .{ .lines = version_lines, .vars = try ctx.list(ScriptVar, &.{
            .{ .name = "VERSION_JSON", .value = .{ .in = v.file } },
            .{ .name = "VERSION_FIELD", .value = .{ .lit = v.field } },
        }) } }}),
    };
    const steps = try ctx.concat(Step, &.{ &.{.{ .script = .{ .lines = check_lines, .vars = vars } }}, version_steps, &.{.{ .script = .{ .lines = stage_lines } }} });
    const out = try exec.runStep(ctx, input, info, .{ .steps = steps, .pass_through_env = &.{"PATH"}, .toolchains = toolchains });
    return release.addProvider(ctx, out, .{ .path = try ctx.print("{s}/{s}", .{ out_dir, asset }), .version_file = version_file });
}

fn workspaceRelative(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

fn versionFrom(ctx: *sr.Context, input: sr.Input) sr.Error!Version {
    if (!attr.has(input, "version_from")) return .none;
    const bad = "attribute 'version_from' must be a JSON file, optionally followed by a field name";
    const parts = attr.stringList(ctx, input, "version_from") catch |err| switch (err) {
        error.RuleFailed => return ctx.fail(bad, .{}),
        else => return err,
    };
    for (parts) |p| if (p.len == 0) return ctx.fail(bad, .{});
    return switch (parts.len) {
        1 => .{ .from_json = .{ .file = try target.qualify(ctx, input, parts[0]), .field = "version" } },
        2 => .{ .from_json = .{ .file = try target.qualify(ctx, input, parts[0]), .field = parts[1] } },
        else => ctx.fail(bad, .{}),
    };
}

fn archCodes(ctx: *sr.Context, arch: []const u8) sr.Error!ArchCodes {
    if (std.mem.eql(u8, arch, "x64")) return .{ .elf_machine = "003e", .macho_cputype = "01000007" };
    if (std.mem.eql(u8, arch, "arm64")) return .{ .elf_machine = "00b7", .macho_cputype = "0100000c" };
    return ctx.fail("attribute 'arch' must be 'x64' or 'arm64', got '{s}'", .{arch});
}

fn safeWord(ctx: *sr.Context, input: sr.Input, key: []const u8) sr.Error![]const u8 {
    const value = try attr.requiredString(ctx, input, key);
    const ok = value.len > 0 and value[0] != '.' and for (value) |b| {
        if (!std.ascii.isAlphanumeric(b) and b != '.' and b != '_' and b != '-') break false;
    } else true;
    if (!ok) return ctx.fail("attribute '{s}' must be letters, digits, '.', '_' or '-', got '{s}'", .{ key, value });
    return value;
}

const testing = sr.testing;

const asset_input: sr.Input = .{
    .label = "//apps/regent:release-asset",
    .pkg = "apps/regent",
    .deps = &.{.{ .label = "//apps/regent:smoke", .providers = &.{.{ .name = "ExecutableInfo", .fields = &.{.{ .key = "path", .value = .{ .string = "dist/regent" } }} }} }},
};

const Attrs = []const struct { []const u8, sr.Value };

fn attrsFor(t: *testing.Fixture, os: []const u8, arch: []const u8, extra: Attrs) !Attrs {
    return t.ctx.concat(struct { []const u8, sr.Value }, &.{ &.{ .{ "asset_name", testing.str("regent") }, .{ "os", testing.str(os) }, .{ "arch", testing.str(arch) } }, extra });
}

fn rendered(ctx: *sr.Context, asset_vars: []const []const u8, version_vars: []const []const u8) ![]const []const u8 {
    const version: []const []const u8 = if (version_vars.len == 0) &.{} else try ctx.concat([]const u8, &.{ version_vars, version_lines });
    const body = try ctx.concat([]const u8, &.{
        &.{ "set -eu", "cd \"$SINDRI_WORKSPACE_ROOT\"", "LABEL='//apps/regent:release-asset'", "BIN='dist/regent'" },
        asset_vars,
        check_lines,
        version,
        stage_lines,
    });
    return ctx.list([]const u8, &.{ "/bin/sh", "-c", try std.mem.join(ctx.arena, "\n", body), "--" });
}

fn expectStaged(t: *testing.Fixture, attrs: Attrs, asset_vars: []const []const u8, version_vars: []const []const u8, toolchains: []const []const u8, info: release.AssetInfo) !void {
    const out = try t.run(@This(), try t.withAttrs(asset_input, attrs));
    const spec = out.run_spec.?;
    try std.testing.expectEqualDeep(try rendered(&t.ctx, asset_vars, version_vars), spec.entrypoint);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"PATH"}), spec.pass_through_env);
    try std.testing.expectEqualDeep(toolchains, spec.toolchains);
    try std.testing.expectEqual(sr.Exec.any, spec.exec);
    try std.testing.expectEqualDeep(@as([]const sr.Provider, &.{
        .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 0 } }} },
        .{ .name = "ExecutableInfo", .fields = &.{.{ .key = "path", .value = .{ .string = "dist/regent" } }} },
        try release.provider(&t.ctx, info),
    }), out.providers);
}

const linux_x64 = [_][]const u8{ "OUT='dist/release-assets'", "ASSET='regent-linux-x64'", "OS='linux'", "ARCH='x64'", "ELF_WANT='003e'", "MACHO_WANT='01000007'" };

test "stages the asset under its name, platform and out_dir" {
    var t = testing.Fixture.init();
    defer t.deinit();
    try expectStaged(&t, try attrsFor(&t, "darwin", "arm64", &.{}), &.{ "OUT='dist/release-assets'", "ASSET='regent-darwin-arm64'", "OS='darwin'", "ARCH='arm64'", "ELF_WANT='00b7'", "MACHO_WANT='0100000c'" }, &.{}, &.{}, .{ .path = "dist/release-assets/regent-darwin-arm64", .version_file = "" });
    try expectStaged(&t, try attrsFor(&t, "linux", "x64", &.{.{ "out_dir", testing.str("out/my assets") }}), &.{ "OUT='out/my assets'", "ASSET='regent-linux-x64'", "OS='linux'", "ARCH='x64'", "ELF_WANT='003e'", "MACHO_WANT='01000007'" }, &.{}, &.{}, .{ .path = "out/my assets/regent-linux-x64", .version_file = "" });
    try expectStaged(&t, &.{ .{ "asset_name", testing.str("regent-cli_1.x") }, .{ "os", testing.str("linux") }, .{ "arch", testing.str("arm64") } }, &.{ "OUT='dist/release-assets'", "ASSET='regent-cli_1.x-linux-arm64'", "OS='linux'", "ARCH='arm64'", "ELF_WANT='00b7'", "MACHO_WANT='0100000c'" }, &.{}, &.{}, .{ .path = "dist/release-assets/regent-cli_1.x-linux-arm64", .version_file = "" });
}

test "version_from reads the version from a JSON file of the package with bun" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const info: release.AssetInfo = .{ .path = "dist/release-assets/regent-linux-x64", .version_file = "dist/release-assets/regent-linux-x64.version" };
    try expectStaged(&t, try attrsFor(&t, "linux", "x64", &.{.{ "version_from", testing.str("package.json") }}), &linux_x64, &.{ "VERSION_JSON='apps/regent/package.json'", "VERSION_FIELD='version'" }, &.{"bun"}, info);
    try expectStaged(&t, try attrsFor(&t, "linux", "x64", &.{.{ "version_from", try t.strs(&.{ "it's $meta.json", "release" }) }}), &linux_x64, &.{ "VERSION_JSON='apps/regent/it'\\''s $meta.json'", "VERSION_FIELD='release'" }, &.{"bun"}, info);
}

test "names the attribute or dep that is wrong" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const bad_out_dir = "attribute 'out_dir' must be a workspace-relative path without '..'";
    const bad_version_from = "attribute 'version_from' must be a JSON file, optionally followed by a field name";
    const cases = [_]struct { Attrs, []const u8 }{
        .{ try attrsFor(&t, "windows", "x64", &.{}), "attribute 'os' must be 'linux' or 'darwin', got 'windows'" },
        .{ try attrsFor(&t, "linux", "riscv64", &.{}), "attribute 'arch' must be 'x64' or 'arm64', got 'riscv64'" },
        .{ (try attrsFor(&t, "linux", "x64", &.{}))[0..2], "missing required string attribute 'arch'" },
        .{ &.{ .{ "asset_name", testing.str("re gent") }, .{ "os", testing.str("linux") }, .{ "arch", testing.str("x64") } }, "attribute 'asset_name' must be letters, digits, '.', '_' or '-', got 're gent'" },
        .{ &.{ .{ "asset_name", testing.str(".hidden") }, .{ "os", testing.str("linux") }, .{ "arch", testing.str("x64") } }, "attribute 'asset_name' must be letters, digits, '.', '_' or '-', got '.hidden'" },
        .{ try attrsFor(&t, "linux", "x64", &.{.{ "out_dir", testing.str("../elsewhere") }}), bad_out_dir },
        .{ try attrsFor(&t, "linux", "x64", &.{.{ "out_dir", testing.str("/tmp/x") }}), bad_out_dir },
        .{ try attrsFor(&t, "linux", "x64", &.{.{ "out_dir", testing.str("") }}), bad_out_dir },
        .{ try attrsFor(&t, "linux", "x64", &.{.{ "version_from", testing.str("") }}), bad_version_from },
        .{ try attrsFor(&t, "linux", "x64", &.{.{ "version_from", try t.strs(&.{ "a.json", "b", "c" }) }}), bad_version_from },
    };
    for (cases) |c| try t.expectFailure(@This(), try t.withAttrs(asset_input, c[0]), c[1]);
    var no_exec = try t.withAttrs(asset_input, try attrsFor(&t, "linux", "x64", &.{}));
    no_exec.deps = &.{};
    try t.expectFailure(@This(), no_exec, "deps must include a target that provides ExecutableInfo (for example a bun_compile target)");
}
