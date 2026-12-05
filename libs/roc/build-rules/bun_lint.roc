app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action
import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Bun
import pf.Target

declared_providers = ["DefaultInfo", "CheckInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	Attr.reject(input, "hermetic", "`bun_lint` is always a cached action; use `bun_lint_workspace` to lint the workspace")?
	paths = Bun.paths_or_root(input)?
	Ok(Target.as_check(Bun.cached_target(input, { steps: [Run(lint(paths))], install: Bool.False, extra_outputs: [] })))
}

lint : List(Str) -> Cmd
lint = |paths| Cmd.new("bun").arg("lint").args(paths.map(|p| In(p))).rest()

with_attrs = |attrs| Rule.with_attrs(Rule.blank_input, attrs)

expect
	[
		with_attrs([]),
		with_attrs([("paths", Array([String("apps/regent"), String("libs/ts")]))]),
		with_attrs([("hermetic", Bool(Bool.False))]),
		with_attrs([("paths", Number("1"))]),
	].map(|input| Bun.commands_of(rule(input)).map_ok(|(action, _)| action))
		== [
			Ok(Ok(Action.render(Bun.action_prelude(Bool.False).append(Run(Cmd.new("bun").arg("lint").input(".").rest())), Sandbox))),
			Ok(Ok(Action.render(Bun.action_prelude(Bool.False).append(Run(Cmd.new("bun").arg("lint").input("apps/regent").input("libs/ts").rest())), Sandbox))),
			Err("`bun_lint` is always a cached action; use `bun_lint_workspace` to lint the workspace"),
			Err("attribute 'paths' must be a string or a list of strings"),
		]

expect
	match rule(with_attrs([])) {
		Ok({ actions: [{ argv: ["/bin/sh", "-c", s, ..], toolchains: ["bun"], .. }], .. }) => !s.contains("bun install") and s.ends_with("\nexec 'bun' 'lint' '.' \"\$@\"")
		_ => Bool.False
	}

expect
	rule(with_attrs([])).map_ok(|out| out.providers.map(|p| p.name)) == Ok(["DefaultInfo", "CheckInfo"])
