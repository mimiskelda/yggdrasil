const std = @import("std");
const sr = @import("sindri_rule");
const attr = sr.attr;
const target = sr.target;
const exec = sr.exec;
const Cmd = sr.cmd.Cmd;
const Arg = sr.cmd.Arg;
const ScriptVar = sr.action.ScriptVar;

pub const declared_providers = .{ "DefaultInfo", "ExecutableInfo", "TestInfo" };

pub const script_lines = sr.action.scriptLines(
    \\fail() { printf '%s: %s\n' "$LABEL" "$1" >&2; exit 1; }
    \\[ -f "$BIN" ] && [ -s "$BIN" ] || fail "$BIN is missing or empty"
    \\[ -x "$BIN" ] || fail "$BIN is not executable"
    \\case "$BIN" in /*) ;; *) BIN="$PWD/$BIN" ;; esac
    \\if [ "$KIND" = json ]; then
    \\  EXPECTED=$(bun -e 'const [f, k] = process.argv.slice(-2); const v = JSON.parse(require("fs").readFileSync(f, "utf8"))[k]; if (typeof v !== "string" || !v) process.exit(1); process.stdout.write(v);' "$JSON_FILE" "$JSON_FIELD") || fail "cannot read string field '$JSON_FIELD' from $JSON_FILE"
    \\fi
    \\smoke_run() {
    \\  T=$(mktemp -d "${TMPDIR:-/tmp}/sindri-smoke.XXXXXX")
    \\  trap 'rm -rf "$T"' EXIT
    \\  mkdir "$T/home"
    \\  set +e
    \\  (cd "$T/home" && exec env -i HOME="$T/home" XDG_STATE_HOME="$T/home" TMPDIR="$T/home" PATH=/usr/bin:/bin "$BIN" "$@") >"$T/stdout" 2>"$T/stderr"
    \\  STATUS=$?
    \\  set -e
    \\  ESC=$(printf '\033')
    \\  OUT=$(sed "s/${ESC}\[[0-9;]*[A-Za-z]//g" "$T/stdout")
    \\  RUN="$(basename "$BIN") $*"
    \\  if [ "$STATUS" != "$WANT" ]; then cat "$T/stderr" >&2; fail "'$RUN' exited with status $STATUS, expected $WANT"; fi
    \\  case "$KIND" in
    \\    equals|json) [ "$OUT" = "$EXPECTED" ] || fail "'$RUN' printed '$OUT', expected '$EXPECTED'" ;;
    \\    matches) printf '%s\n' "$OUT" | grep -E -q -- "$PATTERN" || fail "'$RUN' output does not match /$PATTERN/: '$OUT'" ;;
    \\  esac
    \\  printf '%s: ok (%s)\n' "$LABEL" "$RUN"
    \\}
);

const Check = union(enum) {
    none,
    equals: []const u8,
    matches: []const u8,
    json: struct { file: []const u8, field: []const u8 },
};

pub fn rule(ctx: *sr.Context, input: sr.Input) sr.Error!sr.Output {
    const info = try exec.fromDeps(ctx, input);
    const args = try attr.optionalStringList(ctx, input, "args");
    const exit_code = try exitCode(ctx, input);
    const check = try outputCheck(ctx, input);
    const toolchains: []const []const u8 = if (check == .json) &.{"bun"} else &.{};
    const want = try ctx.print("{d}", .{exit_code});
    const check_vars: []const ScriptVar = switch (check) {
        .none => &.{.{ .name = "KIND", .value = .{ .lit = "none" } }},
        .equals => |text| try ctx.list(ScriptVar, &.{ .{ .name = "KIND", .value = .{ .lit = "equals" } }, .{ .name = "EXPECTED", .value = .{ .lit = text } } }),
        .matches => |pattern| try ctx.list(ScriptVar, &.{ .{ .name = "KIND", .value = .{ .lit = "matches" } }, .{ .name = "PATTERN", .value = .{ .lit = pattern } } }),
        .json => |j| try ctx.list(ScriptVar, &.{ .{ .name = "KIND", .value = .{ .lit = "json" } }, .{ .name = "JSON_FILE", .value = .{ .in = j.file } }, .{ .name = "JSON_FIELD", .value = .{ .lit = j.field } } }),
    };
    const vars = try ctx.concat(ScriptVar, &.{ &.{
        .{ .name = "LABEL", .value = .{ .lit = input.label } },
        .{ .name = "BIN", .value = .{ .in = info.path } },
        .{ .name = "WANT", .value = .{ .lit = want } },
    }, check_vars });
    const run_args = try ctx.arena.alloc(Arg, args.len);
    for (args, run_args) |a, *r| r.* = .{ .lit = a };
    const smoke_run = try Cmd.init("smoke_run").args(ctx, run_args);
    const out = try exec.runStep(ctx, input, info, .{
        .steps = &.{ .{ .script = .{ .lines = script_lines, .vars = vars } }, .{ .run = smoke_run } },
        .pass_through_env = &.{ "PATH", "HOME", "TMPDIR" },
        .toolchains = toolchains,
    });
    return target.runOnTarget(try target.asTest(ctx, out));
}

fn exitCode(ctx: *sr.Context, input: sr.Input) sr.Error!i64 {
    const invalid = "attribute 'exit_code' must be an integer from 0 to 255";
    const value = attr.get(input, "exit_code") orelse return 0;
    const text = switch (value) {
        .number_string => |n| n,
        else => return ctx.fail(invalid, .{}),
    };
    if (std.mem.indexOfAny(u8, text, "eE") != null) return ctx.fail(invalid, .{});
    const code = std.fmt.parseInt(i64, text, 10) catch return ctx.fail(invalid, .{});
    if (code < 0 or code > 255) return ctx.fail(invalid, .{});
    return code;
}

fn outputCheck(ctx: *sr.Context, input: sr.Input) sr.Error!Check {
    var present: usize = 0;
    var which: []const u8 = "";
    for ([_][]const u8{ "expected_output", "output_matches", "expected_output_from" }) |key| {
        if (attr.has(input, key)) {
            present += 1;
            which = key;
        }
    }
    if (present == 0) return .none;
    if (present > 1) return ctx.fail("set at most one of 'expected_output', 'output_matches' and 'expected_output_from'", .{});
    if (std.mem.eql(u8, which, "expected_output")) {
        return .{ .equals = attr.strictString(input, which) catch return ctx.fail("attribute 'expected_output' must be a string", .{}) };
    }
    if (std.mem.eql(u8, which, "output_matches")) {
        const pattern = attr.strictString(input, which) catch "";
        if (pattern.len == 0) return ctx.fail("attribute 'output_matches' must be a non-empty string", .{});
        return .{ .matches = pattern };
    }
    const bad = "attribute 'expected_output_from' must be a JSON file, optionally followed by a field name";
    const parts = attr.stringList(ctx, input, which) catch |err| switch (err) {
        error.RuleFailed => return ctx.fail(bad, .{}),
        else => return err,
    };
    for (parts) |p| if (p.len == 0) return ctx.fail(bad, .{});
    return switch (parts.len) {
        1 => .{ .json = .{ .file = try target.qualify(ctx, input, parts[0]), .field = "version" } },
        2 => .{ .json = .{ .file = try target.qualify(ctx, input, parts[0]), .field = parts[1] } },
        else => ctx.fail(bad, .{}),
    };
}

const testing = sr.testing;

const smoke: sr.Input = .{
    .label = "//apps/regent:smoke",
    .pkg = "apps/regent",
    .deps = &.{.{ .label = "//apps/regent:native", .providers = &.{.{ .name = "ExecutableInfo", .fields = &.{.{ .key = "path", .value = .{ .string = "dist/regent" } }} }} }},
};

fn rendered(ctx: *sr.Context, check_vars: []const []const u8, run_args: []const u8) ![]const []const u8 {
    const body = try ctx.concat([]const u8, &.{
        &.{ "set -eu", "cd \"$SINDRI_WORKSPACE_ROOT\"", "LABEL='//apps/regent:smoke'", "BIN='dist/regent'" },
        check_vars,
        script_lines,
        &.{try ctx.print("'smoke_run'{s}", .{run_args})},
    });
    return ctx.list([]const u8, &.{ "/bin/sh", "-c", try std.mem.join(ctx.arena, "\n", body), "--" });
}

test "renders the checks as quoted variables before the script and runs smoke_run with the args" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const cases = [_]struct { attrs: []const struct { []const u8, sr.Value }, vars: []const []const u8, args: []const u8, toolchains: []const []const u8 }{
        .{ .attrs = &.{}, .vars = &.{ "WANT='0'", "KIND='none'" }, .args = "", .toolchains = &.{} },
        .{ .attrs = &.{ .{ "args", testing.str("--version") }, .{ "expected_output_from", testing.str("package.json") } }, .vars = &.{ "WANT='0'", "KIND='json'", "JSON_FILE='apps/regent/package.json'", "JSON_FIELD='version'" }, .args = " '--version'", .toolchains = &.{"bun"} },
        .{ .attrs = &.{ .{ "args", testing.str("--bogus") }, .{ "exit_code", testing.num("2") }, .{ "output_matches", testing.str("USAGE") } }, .vars = &.{ "WANT='2'", "KIND='matches'", "PATTERN='USAGE'" }, .args = " '--bogus'", .toolchains = &.{} },
        .{ .attrs = &.{ .{ "args", testing.str("it's") }, .{ "expected_output", testing.str("it's $HOME") } }, .vars = &.{ "WANT='0'", "KIND='equals'", "EXPECTED='it'\\''s $HOME'" }, .args = " 'it'\\''s'", .toolchains = &.{} },
    };
    for (cases) |c| {
        const out = try t.run(@This(), try t.withAttrs(smoke, c.attrs));
        const spec = out.run_spec.?;
        try std.testing.expectEqualDeep(try rendered(&t.ctx, c.vars, c.args), spec.entrypoint);
        try std.testing.expectEqualDeep(c.toolchains, spec.toolchains);
        try std.testing.expectEqual(sr.Exec.target, spec.exec);
        try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "PATH", "HOME", "TMPDIR" }), spec.pass_through_env);
    }
}

test "re-exports the executable and is a test" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const out = try t.run(@This(), smoke);
    try std.testing.expectEqualDeep(@as([]const sr.Provider, &.{
        .{ .name = "DefaultInfo", .fields = &.{.{ .key = "files", .value = .{ .depset = 0 } }} },
        .{ .name = "ExecutableInfo", .fields = &.{.{ .key = "path", .value = .{ .string = "dist/regent" } }} },
        .{ .name = "TestInfo" },
    }), out.providers);
}

test "names the attribute that is out of range or conflicting" {
    var t = testing.Fixture.init();
    defer t.deinit();
    const invalid = "attribute 'exit_code' must be an integer from 0 to 255";
    for ([_]sr.Value{ testing.num("256"), testing.num("-1"), testing.str("1"), testing.num("1e2"), testing.num("1E0"), testing.num("1.5") }) |v| {
        try t.expectFailure(@This(), try t.withAttrs(smoke, &.{.{ "exit_code", v }}), invalid);
    }
    try t.expectFailure(@This(), try t.withAttrs(smoke, &.{ .{ "expected_output", testing.str("1") }, .{ "output_matches", testing.str("1") } }), "set at most one of 'expected_output', 'output_matches' and 'expected_output_from'");
    try t.expectFailure(@This(), try t.withAttrs(smoke, &.{.{ "expected_output", try t.strs(&.{"1"}) }}), "attribute 'expected_output' must be a string");
    try t.expectFailure(@This(), try t.withAttrs(smoke, &.{.{ "output_matches", testing.str("") }}), "attribute 'output_matches' must be a non-empty string");
    const from = "attribute 'expected_output_from' must be a JSON file, optionally followed by a field name";
    try t.expectFailure(@This(), try t.withAttrs(smoke, &.{.{ "expected_output_from", try t.strs(&.{}) }}), from);
    try t.expectFailure(@This(), try t.withAttrs(smoke, &.{.{ "expected_output_from", try t.strs(&.{ "a.json", "" }) }}), from);
    var no_exec = smoke;
    no_exec.deps = &.{};
    try t.expectFailure(@This(), no_exec, "deps must include a target that provides ExecutableInfo (for example a bun_compile target)");
}
