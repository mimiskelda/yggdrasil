app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action exposing [Step]
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Cmd
import pf.Exec
import pf.Target

declared_providers = ["DefaultInfo", "ExecutableInfo", "TestInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	exec = Exec.from_deps(input)?
	args = Attr.optional_string_list(input, "args")?
	exit_code = exit_code_attr(input)?
	check = output_check(input)?
	toolchains =
		match check {
			Json(_, _) => ["bun"]
			_ => []
		}
	steps = smoke_steps({ label: input.label, bin: exec.path, exit_code, check, args })
	Ok(Target.run_on_target(Target.as_test(Exec.run_step(input, exec, { steps, pass_through_env: ["PATH", "HOME", "TMPDIR"], toolchains }))))
}

Check : [NoCheck, Equals(Str), Matches(Str), Json(Str, Str)]

smoke_steps : { label : Str, bin : Str, exit_code : I64, check : Check, args : List(Str) } -> List(Step)
smoke_steps = |smoke| {
	check_vars =
		match smoke.check {
			NoCheck => [("KIND", Lit("none"))]
			Equals(text) => [("KIND", Lit("equals")), ("EXPECTED", Lit(text))]
			Matches(pattern) => [("KIND", Lit("matches")), ("PATTERN", Lit(pattern))]
			Json(file, field) => [("KIND", Lit("json")), ("JSON_FILE", In(file)), ("JSON_FIELD", Lit(field))]
		}
	vars = [("LABEL", Lit(smoke.label)), ("BIN", In(smoke.bin)), ("WANT", Lit(smoke.exit_code.to_str()))].concat(check_vars)
	[Script(script_lines, vars), Run(Cmd.new("smoke_run").args(smoke.args.map(|a| Lit(a))))]
}

exit_code_attr : Input -> Try(I64, Str)
exit_code_attr = |input|
	match Attr.get(input, "exit_code") {
		Err(Absent) => Ok(0)
		Ok(Number(n)) =>
			match parse_i64(n) {
				Ok(code) if code >= 0 and code <= 255 => Ok(code)
				_ => Err("attribute 'exit_code' must be an integer from 0 to 255")
			}
		Ok(_) => Err("attribute 'exit_code' must be an integer from 0 to 255")
	}

parse_i64 : Str -> Try(I64, [BadNumStr])
parse_i64 = |n| if (n.contains("e") or n.contains("E")) Err(BadNumStr) else I64.from_str(n)

output_check : Input -> Try(Check, Str)
output_check = |input| {
	checks = ["expected_output", "output_matches", "expected_output_from"].keep_if(|key| Attr.get(input, key).is_ok())
	match checks {
		[] => Ok(NoCheck)
		["expected_output"] =>
			match Attr.strict_string(input, "expected_output") {
				Ok(text) => Ok(Equals(text))
				Err(_) => Err("attribute 'expected_output' must be a string")
			}
		["output_matches"] =>
			match Attr.strict_string(input, "output_matches") {
				Ok(pattern) if !pattern.is_empty() => Ok(Matches(pattern))
				_ => Err("attribute 'output_matches' must be a non-empty string")
			}
		["expected_output_from"] =>
			match Attr.string_list(input, "expected_output_from") {
				Ok([file]) if !file.is_empty() => Ok(Json(Target.qualify(input, file), "version"))
				Ok([file, field]) if !file.is_empty() and !field.is_empty() => Ok(Json(Target.qualify(input, file), field))
				_ => Err("attribute 'expected_output_from' must be a JSON file, optionally followed by a field name")
			}
		_ => Err("set at most one of 'expected_output', 'output_matches' and 'expected_output_from'")
	}
}

script_lines : List(Str)
script_lines = [
	"fail() { printf '%s: %s\\n' \"\$LABEL\" \"\$1\" >&2; exit 1; }",
	"[ -f \"\$BIN\" ] && [ -s \"\$BIN\" ] || fail \"\$BIN is missing or empty\"",
	"[ -x \"\$BIN\" ] || fail \"\$BIN is not executable\"",
	"case \"\$BIN\" in /*) ;; *) BIN=\"\$PWD/\$BIN\" ;; esac",
	"if [ \"\$KIND\" = json ]; then",
	"  EXPECTED=\$(bun -e 'const [f, k] = process.argv.slice(-2); const v = JSON.parse(require(\"fs\").readFileSync(f, \"utf8\"))[k]; if (typeof v !== \"string\" || !v) process.exit(1); process.stdout.write(v);' \"\$JSON_FILE\" \"\$JSON_FIELD\") || fail \"cannot read string field '\$JSON_FIELD' from \$JSON_FILE\"",
	"fi",
	"smoke_run() {",
	"  T=\$(mktemp -d \"\${TMPDIR:-/tmp}/sindri-smoke.XXXXXX\")",
	"  trap 'rm -rf \"\$T\"' EXIT",
	"  mkdir \"\$T/home\"",
	"  set +e",
	"  (cd \"\$T/home\" && exec env -i HOME=\"\$T/home\" XDG_STATE_HOME=\"\$T/home\" TMPDIR=\"\$T/home\" PATH=/usr/bin:/bin \"\$BIN\" \"\$@\") >\"\$T/stdout\" 2>\"\$T/stderr\"",
	"  STATUS=\$?",
	"  set -e",
	"  ESC=\$(printf '\\033')",
	"  OUT=\$(sed \"s/\${ESC}\\[[0-9;]*[A-Za-z]//g\" \"\$T/stdout\")",
	"  RUN=\"\$(basename \"\$BIN\") \$*\"",
	"  if [ \"\$STATUS\" != \"\$WANT\" ]; then cat \"\$T/stderr\" >&2; fail \"'\$RUN' exited with status \$STATUS, expected \$WANT\"; fi",
	"  case \"\$KIND\" in",
	"    equals|json) [ \"\$OUT\" = \"\$EXPECTED\" ] || fail \"'\$RUN' printed '\$OUT', expected '\$EXPECTED'\" ;;",
	"    matches) printf '%s\\n' \"\$OUT\" | grep -E -q -- \"\$PATTERN\" || fail \"'\$RUN' output does not match /\$PATTERN/: '\$OUT'\" ;;",
	"  esac",
	"  printf '%s: ok (%s)\\n' \"\$LABEL\" \"\$RUN\"",
	"}",
]

smoke = |attrs|
	Rule.with_attrs(
		{
			..Rule.blank_input,
			label: "//apps/regent:smoke",
			pkg: "apps/regent",
			deps: [{ label: "//apps/regent:native", providers: [Exec.provider({ path: "dist/regent" })] }],
		},
		attrs,
	)

run_of : Input -> Try((List(Str), List(Str)), Str)
run_of = |input| Rule.run_spec_of(rule(input)).map_ok(|s| (s.entrypoint, s.toolchains))

rendered : List(Str), Str -> List(Str)
rendered = |check_vars, run_args| {
	vars = ["LABEL='//apps/regent:smoke'", "BIN='dist/regent'"].concat(check_vars)
	["/bin/sh", "-c", Str.join_with(["set -eu", "cd \"\$SINDRI_WORKSPACE_ROOT\""].concat(vars).concat(script_lines).append("'smoke_run'${run_args}"), "\n"), "--"]
}

expect
	[
		smoke([]),
		smoke([("args", String("--version")), ("expected_output_from", String("package.json"))]),
		smoke([("args", Array([String("repo"), String("ls")])), ("expected_output", String(""))]),
		smoke([("args", String("--bogus")), ("exit_code", Number("2")), ("output_matches", String("USAGE"))]),
		smoke([("expected_output_from", Array([String("meta.json"), String("tag")]))]),
		smoke([("exit_code", Number("255"))]),
	].map(run_of)
		== [
			Ok((rendered(["WANT='0'", "KIND='none'"], ""), [])),
			Ok((rendered(["WANT='0'", "KIND='json'", "JSON_FILE='apps/regent/package.json'", "JSON_FIELD='version'"], " '--version'"), ["bun"])),
			Ok((rendered(["WANT='0'", "KIND='equals'", "EXPECTED=''"], " 'repo' 'ls'"), [])),
			Ok((rendered(["WANT='2'", "KIND='matches'", "PATTERN='USAGE'"], " '--bogus'"), [])),
			Ok((rendered(["WANT='0'", "KIND='json'", "JSON_FILE='apps/regent/meta.json'", "JSON_FIELD='tag'"], ""), ["bun"])),
			Ok((rendered(["WANT='255'", "KIND='none'"], ""), [])),
		]

expect
	run_of(smoke([("args", Array([String("a b"), String("it's"), String("\$HOME")])), ("expected_output", String("it's \$HOME"))]))
		== Ok((rendered(["WANT='0'", "KIND='equals'", "EXPECTED='it'\\''s \$HOME'"], " 'a b' 'it'\\''s' '\$HOME'"), []))

expect
	rule(smoke([])).map_ok(|out| out.providers) == Ok([Target.default_info(0), Exec.provider({ path: "dist/regent" }), Target.test_info])

invalid_exit = Err("attribute 'exit_code' must be an integer from 0 to 255")

expect
	[
		smoke([("exit_code", Number("256"))]),
		smoke([("exit_code", Number("-1"))]),
		smoke([("exit_code", String("1"))]),
		smoke([("exit_code", Number("1e2"))]),
		smoke([("exit_code", Number("1E0"))]),
		smoke([("exit_code", Number("1.5"))]),
		smoke([("expected_output", String("1")), ("output_matches", String("1"))]),
		smoke([("expected_output", Array([String("1")]))]),
		smoke([("output_matches", String(""))]),
		smoke([("expected_output_from", Array([]))]),
		smoke([("expected_output_from", Array([String("a.json"), String("")]))]),
		{ ..smoke([]), deps: [] },
	].map(run_of)
		== [
			invalid_exit,
			invalid_exit,
			invalid_exit,
			invalid_exit,
			invalid_exit,
			invalid_exit,
			Err("set at most one of 'expected_output', 'output_matches' and 'expected_output_from'"),
			Err("attribute 'expected_output' must be a string"),
			Err("attribute 'output_matches' must be a non-empty string"),
			Err("attribute 'expected_output_from' must be a JSON file, optionally followed by a field name"),
			Err("attribute 'expected_output_from' must be a JSON file, optionally followed by a field name"),
			Err("deps must include a target that provides ExecutableInfo (for example a bun_compile target)"),
		]

expect
	Rule.execs_of(rule(smoke([]))) == Ok([Target])
