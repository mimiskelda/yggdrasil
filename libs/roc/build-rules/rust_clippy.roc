app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action exposing [Step]
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Rust
import pf.Target

declared_providers = ["DefaultInfo", "CheckInfo"]

rule : Input -> Try(Output, Str)
rule = |input|
	match Attr.get(input, "target") {
		Ok(_) => Err("rust_clippy lints for the host only: remove attribute 'target'")
		Err(Absent) => {
			runtime = Rust.zig_cc_runtime(input)?
			deps = Rust.cargo_deps(input, Clippy)?
			check = Rust.fresh_deps_check(input, lint_cmd(input))?
			Ok(Target.as_check(Rust.cached_target(input, { target: Host, runtime, deps, steps: [Rust.clippy_config].concat(check).append(clippy_run(input)) })))
		}
	}

clippy_steps : Input -> List(Step)
clippy_steps = |input| [Rust.clippy_config, clippy_run(input)]

lint_cmd = |input| Rust.cargo("clippy").args(Rust.package_selector(input)).args([Lit("--all-targets"), Rust.target_arg])

clippy_run : Input -> Step
clippy_run = |input| Run(lint_cmd(input).args([Lit("--"), Lit("-D"), Lit("warnings")]))

test_input = |attrs| Rule.with_attrs({ ..Rule.blank_input, pkg: "libs/rust/greet", name: "clippy", srcs: ["Cargo.toml"], src_artifact_ids: [4], deps: [Rust.runtime_dep] }, attrs)

expect {
	config = "printf '[net]\\noffline = true\\n[source.crates-io]\\nreplace-with = \"sindri\"\\n[source.sindri]\\ndirectory = \"%s\"\\n' \"\$STORE\" > \"\$CARGO_HOME/config.toml\""
	clippy = |selector| ["'cargo_offline' 'clippy'"].concat(selector).concat(["'--all-targets' '--target' \"\$TARGET\" '--' '-D' 'warnings'"])
	rendered = |input| Action.render(clippy_steps(input), Sandbox)
	(rendered(test_input([])) == ["/bin/sh", "-c", Str.join_with(["set -eu", config, Str.join_with(clippy(["'--manifest-path' 'libs/rust/greet/Cargo.toml'"]), " ")], "\n"), "--"])
		and (rendered(test_input([("package", String("greet-cli"))])) == ["/bin/sh", "-c", Str.join_with(["set -eu", config, Str.join_with(clippy(["'-p' 'greet-cli'"]), " ")], "\n"), "--"])
}

expect
	match rule(test_input([])) {
		Ok({ actions: [action], run_spec: Some(_), providers: [_, { name: "CheckInfo", .. }], .. }) =>
			(action.argv == Action.render(Rust.prelude(Host, Runtime("zig-cc-runtime")).concat(clippy_steps(test_input([]))), Sandbox))
				and (action.outputs == [])
				and (action.toolchains == ["rust", "cargo_crates", "zig"])
		_ => Bool.False
	}

expect rule(test_input([("target", String("x86_64-unknown-linux-gnu"))])) == Err("rust_clippy lints for the host only: remove attribute 'target'")
