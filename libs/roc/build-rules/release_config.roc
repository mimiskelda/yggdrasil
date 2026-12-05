app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Bun
import pf.Target

declared_providers = ["DefaultInfo", "FixInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	Attr.check_moved(input, "release_config_check")?
	Ok(Target.as_fix(Bun.script_target(input, Attr.required_string(input, "script")?, [])))
}

expect
	[
		Rule.blank_input,
		Rule.with_attrs(Rule.blank_input, [("script", Array([String("tools/rc.ts")]))]),
		Rule.with_attrs(Rule.blank_input, [("check", Bool(Bool.True))]),
	]
		.map(|input| Rule.run_spec_of(rule(input)).map_ok(|s| (s.entrypoint, s.toolchains)))
		== [
			Err("missing required string attribute 'script'"),
			Ok((["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\nexec 'bun' 'tools/rc.ts' \"\$@\"", "--"], ["bun"])),
			Err("attribute 'check' is gone: use the `release_config_check` rule for the check"),
		]

expect
	match rule(Rule.with_attrs(Rule.blank_input, [("script", String("tools/rc.ts"))])) {
		Ok({ actions: [], run_spec: Some({ entrypoint: [_, _, script, ..], .. }), providers: [_, { name: "FixInfo", .. }], .. }) =>
			!script.contains("install")
		_ => Bool.False
	}
