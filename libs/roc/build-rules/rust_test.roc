app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action
import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Rust
import pf.Target

declared_providers = ["DefaultInfo", "TestInfo"]

rule : Input -> Try(Output, Str)
rule = |input|
	match Attr.get(input, "target") {
		Ok(_) => Err("rust_test runs on the host only: remove attribute 'target'")
		Err(Absent) => {
			runtime = Rust.zig_cc_runtime(input)?
			deps = Rust.cargo_deps(input, Test)?
			check = Rust.fresh_deps_check(input, test_cmd(input).arg("--no-run"))?
			Ok(Target.on_target(Target.as_test(Rust.cached_target(input, { target: Host, runtime, deps, steps: check.append(Run(test_cmd(input))) }))))
		}
	}

test_cmd : Input -> Cmd
test_cmd = |input| Rust.cargo("test").args(Rust.package_selector(input)).args([Rust.target_arg])

test_input = |attrs| Rule.with_attrs({ ..Rule.blank_input, pkg: "libs/rust/greet", name: "test", srcs: ["Cargo.toml"], src_artifact_ids: [4], deps: [Rust.runtime_dep] }, attrs)

expect
	[test_input([]), test_input([("package", String("greet-cli"))])].map(|input| test_cmd(input).render())
		== [
			["cargo_offline", "test", "--manifest-path", "libs/rust/greet/Cargo.toml", "--target", "\$TARGET"],
			["cargo_offline", "test", "-p", "greet-cli", "--target", "\$TARGET"],
		]

expect
	match rule(test_input([])) {
		Ok({ actions: [action], run_spec: Some(_), providers, .. }) =>
			(action.argv == Action.render(Rust.prelude(Host, Runtime("zig-cc-runtime")).append(Run(test_cmd(test_input([])))), Sandbox))
				and (action.outputs == [])
				and (action.toolchains == ["rust", "cargo_crates", "zig"])
				and providers.contains(Target.test_info)
		_ => Bool.False
	}

expect rule(test_input([("target", String("x86_64-unknown-linux-gnu"))])) == Err("rust_test runs on the host only: remove attribute 'target'")

expect rule({ ..test_input([]), deps: [] }) == Err("no dep provides ZigCcRuntimeInfo: add //:zig-cc-runtime to this target's deps")

expect
	Rule.execs_of(rule(test_input([]))) == Ok([Target, Target])
