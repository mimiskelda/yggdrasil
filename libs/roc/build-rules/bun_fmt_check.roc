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
	Attr.always_checks(input, "bun_fmt_check")?
	Attr.reject(input, "hermetic", "`bun_fmt_check` is always a cached action; use `bun_fmt_check_workspace` to check the workspace")?
	paths = Bun.paths_or_root(input)?
	Ok(Target.as_check(Bun.cached_target(input, { steps: [Run(fmt_check(paths))], install: Bool.False, extra_outputs: [] })))
}

fmt_check : List(Str) -> Cmd
fmt_check = |paths| Cmd.new("bun").arg("fmt").flag("--check").args(paths.map(|p| In(p))).rest()

with_attrs = |attrs| Rule.with_attrs(Rule.blank_input, attrs)

expect
	[
		with_attrs([]),
		with_attrs([("paths", Array([String("apps"), String("libs")]))]),
		with_attrs([("hermetic", Bool(Bool.False))]),
		with_attrs([("check", Bool(Bool.True))]),
	].map(|input| Bun.commands_of(rule(input)).map_ok(|(action, _)| action))
		== [
			Ok(Ok(Action.render(Bun.action_prelude(Bool.False).append(Run(Cmd.new("bun").arg("fmt").flag("--check").input(".").rest())), Sandbox))),
			Ok(Ok(Action.render(Bun.action_prelude(Bool.False).append(Run(Cmd.new("bun").arg("fmt").flag("--check").input("apps").input("libs").rest())), Sandbox))),
			Err("`bun_fmt_check` is always a cached action; use `bun_fmt_check_workspace` to check the workspace"),
			Err("`bun_fmt_check` always checks; remove `check`"),
		]

expect
	match rule(with_attrs([])) {
		Ok({ actions: [{ argv: ["/bin/sh", "-c", s, ..], toolchains: ["bun"], .. }], providers: [_, { name: "CheckInfo", .. }], .. }) => !s.contains("bun install")
		_ => Bool.False
	}
