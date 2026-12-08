app [declared_providers, rule] { pf: platform "../../platform/main.roc" }

import pf.Action
import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.Target
import pf.Terraform

declared_providers = ["DefaultInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	dir = Terraform.module_dir(input)?
	t = Terraform.tool(input)
	steps = [
		RunToStderr(Terraform.in_module(t, dir, "init")),
		Run(Cmd.new("acme-tf").arg("plan").arg("--dir=${dir}").rest()),
	]
	Ok(Target.run_target(input, { entrypoint: Action.render(steps, Workspace), pass_through_env: ["*"], externals: [], toolchains: [t.toolchain] }))
}
