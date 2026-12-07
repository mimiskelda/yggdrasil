app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Target
import pf.Terraform

declared_providers = ["DefaultInfo", "TerraformModuleInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	out = Target.source_group(input)
	Ok({ ..out, providers: out.providers.append(Terraform.module_provider(input)) })
}

expect
	match rule({ ..Rule.blank_input, pkg: "infra/live", name: "live", src_artifact_ids: [3, 5], deps: [{ label: "//infra/modules/network:network", providers: [Target.default_info(7)] }] }) {
		Ok(out) =>
			(out.actions == [])
				and (out.run_spec == None)
				and (out.depsets == [{ direct: [3, 5], generated: [], transitive: [7] }])
				and (out.providers == [Target.default_info(0), { name: "TerraformModuleInfo", fields: [{ key: "dir", value: String("infra/live") }] }])
		Err(_) => Bool.False
	}
