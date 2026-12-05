app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action
import pf.Rule exposing [Input, Output]
import pf.Rust
import pf.Target

declared_providers = ["DefaultInfo", "ZigCcRuntimeInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	dir = Target.qualify(input, input.name)
	actions = Rust.cargo_targets.map(|(triple, _)| runtime_action(triple, "${dir}/${triple}.tar"))
	Ok({
		depsets: [Target.inputs_depset(input), { direct: [], generated: actions.join_map(|a| a.outputs), transitive: [] }],
		actions,
		run_spec: None,
		providers: [Target.default_info(1), Rust.runtime_provider(dir)],
		externals: [],
	})
}

runtime_action : Str, Str -> Rule.Action
runtime_action = |triple, archive|
	Action.new(0)
		.steps(Rust.runtime_steps(triple, archive))
		.toolchains(["rust", "zig"])
		.env(Rust.zig_cache_epoch.key, Rust.zig_cache_epoch.value)
		.build()

expect
	match rule({ ..Rule.blank_input, name: "zig-cc-runtime" }) {
		Ok({ actions, depsets: [_, archives], providers, run_spec: None, .. }) =>
			(actions.map(|a| (a.argv, a.outputs, a.toolchains, a.env)) == Rust.cargo_targets.map(|(t, _)| (Action.render(Rust.runtime_steps(t, "zig-cc-runtime/${t}.tar"), Sandbox), ["zig-cc-runtime/${t}.tar"], ["rust", "zig"], [{ key: "PATH", value: "/usr/bin:/bin" }, Rust.zig_cache_epoch])))
				and (archives.generated == Rust.cargo_targets.map(|(t, _)| "zig-cc-runtime/${t}.tar"))
				and (providers == [Target.default_info(1), Rust.runtime_provider("zig-cc-runtime")])
				and (Rust.zig_cc_runtime({ ..Rule.blank_input, deps: [{ label: "//:zig-cc-runtime", providers }] }) == Ok(Runtime("zig-cc-runtime")))
		_ => Bool.False
	}
