app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Target

declared_providers = ["DefaultInfo"]

rule : Input -> Try(Output, Str)
rule = |input| Ok(Target.source_group(input))

expect
	match rule({ ..Rule.blank_input, pkg: "libs/rust/core", name: "core", src_artifact_ids: [4], deps: [{ label: "//:cargo-workspace", providers: [Target.default_info(9)] }] }) {
		Ok(out) =>
			(out.actions == [])
				and (out.run_spec == None)
				and (out.depsets == [{ direct: [4], generated: [], transitive: [9] }])
				and (out.providers == [Target.default_info(0)])
		Err(_) => Bool.False
	}
