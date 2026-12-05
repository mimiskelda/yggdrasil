app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Bun
import pf.Target

declared_providers = ["DefaultInfo", "CheckInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	Attr.reject(input, "hermetic", "`bun_check` is always a cached action; use `bun_check_workspace` to type-check the workspace")?
	Ok(Target.as_check(Bun.cached_target(input, { steps: Bun.type_check(Bun.tsconfig_args(input)?), install: Bool.True, extra_outputs: [] })))
}

with_attrs = |attrs| Rule.with_attrs(Rule.blank_input, attrs)

expect
	[
		with_attrs([]),
		with_attrs([("tsconfigs", Array([String("tsconfig.json"), String("tsconfig.test.json")]))]),
		with_attrs([("hermetic", Bool(Bool.False))]),
		with_attrs([("tsconfigs", Bool(Bool.True))]),
	].map(|input| Bun.commands_of(rule(input)).map_ok(|(action, _)| action))
		== [
			Ok(Ok(Action.render(Bun.action_prelude(Bool.True).concat(Bun.type_check(["tsconfig.json"])), Sandbox))),
			Ok(Ok(Action.render(Bun.action_prelude(Bool.True).concat(Bun.type_check(["tsconfig.json", "tsconfig.test.json"])), Sandbox))),
			Err("`bun_check` is always a cached action; use `bun_check_workspace` to type-check the workspace"),
			Err("attribute 'tsconfigs' must be a string or a list of strings"),
		]

expect
	match rule(with_attrs([])) {
		Ok({ actions: [{ platform_properties: [], toolchains: ["bun", "bun_packages"], .. }], .. }) => Bool.True
		_ => Bool.False
	}

expect
	rule(with_attrs([])).map_ok(|out| out.providers.map(|p| p.name)) == Ok(["DefaultInfo", "CheckInfo"])
