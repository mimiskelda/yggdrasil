app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action
import pf.Rule exposing [Input, Output]
import pf.Bun

declared_providers = ["DefaultInfo", "CheckInfo", "WorkspaceInfo"]

rule : Input -> Try(Output, Str)
rule = |input| Ok(Bun.workspace_check(input, Bun.type_check(Bun.tsconfig_args(input)?)))

with_attrs = |attrs| Rule.with_attrs(Rule.blank_input, attrs)

expect
	[
		with_attrs([]),
		with_attrs([("tsconfigs", Array([String("tsconfig.json"), String("tsconfig.test.json")]))]),
		with_attrs([("tsconfigs", Bool(Bool.True))]),
	].map(|input| Bun.commands_of(rule(input)))
		== [
			Ok((Err(NoAction), Action.render([Bun.workspace_install].concat(Bun.type_check(["tsconfig.json"])), Workspace))),
			Ok((Err(NoAction), Action.render([Bun.workspace_install].concat(Bun.type_check(["tsconfig.json", "tsconfig.test.json"])), Workspace))),
			Err("attribute 'tsconfigs' must be a string or a list of strings"),
		]

expect
	rule(with_attrs([])).map_ok(|out| out.providers.map(|p| p.name)) == Ok(["DefaultInfo", "CheckInfo", "WorkspaceInfo"])
