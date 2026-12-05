app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Bun
import pf.Target

declared_providers = ["DefaultInfo", "ServeInfo"]

rule : Input -> Try(Output, Str)
rule = |input| Bun.script_or_entry_target(input).map_ok(|out| Target.with_marker(out, "ServeInfo"))

expect
	match rule(Rule.with_attrs({ ..Rule.blank_input, pkg: "apps/draupnir" }, [("entry_point", String("tools/dev.ts")), ("pass_through_env", String("PORT"))])) {
		Ok({ run_spec: Some({ entrypoint: ["/bin/sh", "-c", script, "--"], pass_through_env, .. }), providers: [_, { name: "ServeInfo", .. }], .. }) =>
			pass_through_env.contains("PORT") and script.ends_with("\nexec 'bun' 'apps/draupnir/tools/dev.ts' \"\$@\"")
		_ => Bool.False
	}

expect
	match rule(Rule.with_attrs({ ..Rule.blank_input, pkg: "apps/heimdall" }, [("entry_point", String("cli.ts")), ("package_name", String("@mimiskelda/heimdall"))])) {
		Ok({ run_spec: Some({ entrypoint: ["/bin/sh", "-c", script, "--"], .. }), .. }) => script.contains("'--filter' '@mimiskelda/heimdall^...'")
		_ => Bool.False
	}
