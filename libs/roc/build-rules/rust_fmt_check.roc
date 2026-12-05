app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action exposing [Step]
import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Rust
import pf.Target

declared_providers = ["DefaultInfo", "CheckInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	Attr.always_checks(input, "rust_fmt_check")?
	srcs = Rust.rustfmt_srcs(input)?
	action = Action.new(0).steps(check_steps(srcs)).toolchains(["rust"]).build()
	Ok(Target.as_check(Rust.cached_output(input, action)))
}

check_steps : List(Str) -> List(Step)
check_steps = |srcs| {
	files = srcs.map(|p| In(p))
	[
		Scratch(["HOME"]),
		RequireFiles(["rustfmt.toml"], "add //:cargo-workspace to this target's deps"),
		Run(Rust.rustfmt_cmd.flag("--check").args(files)),
		Run(Cmd.new("printf").arg("%s is formatted\\n").args(files)),
	]
}

test_input = |attrs| Rule.with_attrs({ ..Rule.blank_input, pkg: "libs/rust/greet", name: "fmt", srcs: ["src/lib.rs", "src/a.rs"], src_artifact_ids: [1, 2] }, attrs)

expect {
	script = Str.join_with(
		[
			"set -eu",
			"export TMPDIR=/tmp HOME=\"\$PWD/.sindri-home\"",
			"mkdir -p \"\$HOME\"",
			"for sindri_f in 'rustfmt.toml'; do",
			"  [ -f \"\$sindri_f\" ] || { printf 'missing input %s: %s\\n' \"\$sindri_f\" 'add //:cargo-workspace to this target'\\''s deps' >&2; exit 1; }",
			"done",
			"'rustfmt' '--config-path' 'rustfmt.toml' '--check' 'libs/rust/greet/src/lib.rs' 'libs/rust/greet/src/a.rs'",
			"exec 'printf' '%s is formatted\\n' 'libs/rust/greet/src/lib.rs' 'libs/rust/greet/src/a.rs'",
		],
		"\n",
	)
	match rule(test_input([])) {
		Ok({ actions: [{ argv, outputs, toolchains, env, .. }], depsets, run_spec: Some(spec), providers: [_, { name: "CheckInfo", .. }], .. }) =>
			(argv == ["/bin/sh", "-c", script, "--"])
				and (outputs == [])
				and (toolchains == ["rust"])
				and (env == [{ key: "PATH", value: "/usr/bin:/bin" }])
				and (depsets == [{ direct: [1, 2], generated: [], transitive: [] }, { direct: [], generated: [], transitive: [] }])
				and (spec.entrypoint == ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"", "--"])
				and (spec.input_depset == 1)
		_ => Bool.False
	}
}

expect
	(rule({ ..Rule.blank_input, name: "fmt" }) == Err("attribute 'srcs' must name at least one file"))
		and (rule({ ..test_input([]), srcs: ["src/lib.rs", "build.zig"] }) == Err("attribute 'srcs' must name only .rs files, got 'libs/rust/greet/build.zig'"))
		and (rule(test_input([("check", Bool(Bool.False))])) == Err("`rust_fmt_check` always checks; remove `check`"))
