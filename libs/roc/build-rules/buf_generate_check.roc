app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action
import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Buf
import pf.Bun
import pf.Target

declared_providers = ["DefaultInfo", "CheckInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	Attr.always_checks(input, "buf_generate_check")?
	generator = Buf.generator(input)?
	extra = Buf.toolchains.concat(Buf.generator_toolchains(generator))
	out = Bun.cached_target(input, { steps: check_steps(generator), install: Bool.True, extra_outputs: [] })
	run_spec =
		match out.run_spec {
			Some(spec) => Some({ ..spec, toolchains: spec.toolchains.concat(extra) })
			None => None
		}
	Ok(Target.as_check({ ..out, actions: out.actions.map(|a| { ..a, toolchains: a.toolchains.concat(extra) }), run_spec }))
}

check_steps : Cmd -> List(Action.Step)
check_steps = |generator| [Buf.require_workspace, Run(generator.flag("--check").rest())]

with_attrs = |attrs| Rule.with_attrs(Rule.blank_input, attrs)

layout = [("scope", String("acme")), ("header", String("Generated. DO NOT EDIT.")), ("gen_root", String("gen"))]

expect
	[
		with_attrs(layout),
		with_attrs([("generator", String("tools/gen.ts"))]),
		with_attrs([("check", Bool(Bool.True))]),
	].map(|input| Bun.commands_of(rule(input)).map_ok(|(action, _)| action))
		== [
			Ok(Ok(Action.render(Bun.action_prelude(Bool.True).concat([Buf.require_workspace, Run(Cmd.new("bun").args([ToolchainPath("rule_scripts", "buf-generate.ts"), Opt("--scope", Lit("acme")), OptEq("--header", Lit("Generated. DO NOT EDIT.")), OptEq("--gen-root", Lit("gen"))]).flag("--check").rest())]), Sandbox))),
			Ok(Ok(Action.render(Bun.action_prelude(Bool.True).concat([Buf.require_workspace, Run(Cmd.new("bun").input("tools/gen.ts").flag("--check").rest())]), Sandbox))),
			Err("`buf_generate_check` always checks; remove `check`"),
		]

expect
	match rule(with_attrs(layout)) {
		Ok({ actions: [{ argv: ["/bin/sh", "-c", script, ..], toolchains: check, .. }], run_spec: Some(replay), providers: [_, { name: "CheckInfo", .. }], .. }) =>
			script.contains("'buf.yaml'") and script.contains("add //:buf-workspace")
				and (check == ["bun", "bun_packages", "buf", "rule_scripts"])
				and (replay.toolchains == ["bun", "buf", "rule_scripts"])
		_ => Bool.False
	}
