app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Bun
import pf.Target

declared_providers = ["DefaultInfo", "CheckInfo", "WorkspaceInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	Attr.always_checks(input, "release_config_check")?
	Ok(Target.as_workspace(Target.as_check(Bun.script_target(input, Attr.required_string(input, "script")?, ["--check"]))))
}

expect
	[
		Rule.blank_input,
		Rule.with_attrs(Rule.blank_input, [("script", String("tools/rc.ts"))]),
		Rule.with_attrs(Rule.blank_input, [("check", Bool(Bool.True))]),
	]
		.map(|input| Rule.run_spec_of(rule(input)).map_ok(|s| (s.entrypoint, s.toolchains)))
		== [
			Err("missing required string attribute 'script'"),
			Ok((["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\nexec 'bun' 'tools/rc.ts' '--check' \"\$@\"", "--"], ["bun"])),
			Err("`release_config_check` always checks; remove `check`"),
		]

expect
	match rule(Rule.with_attrs(Rule.blank_input, [("script", String("tools/rc.ts"))])) {
		Ok({ actions: [], providers: [_, { name: "CheckInfo", .. }, { name: "WorkspaceInfo", .. }], .. }) => Bool.True
		_ => Bool.False
	}
