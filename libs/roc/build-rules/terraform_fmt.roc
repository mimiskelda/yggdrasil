app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Target
import pf.Terraform
import pf.Toolchain

declared_providers = ["DefaultInfo", "FixInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	Attr.check_moved(input, "terraform_fmt_check")?
	dir = Terraform.module_dir(input)?
	t = Terraform.tool(input)
	Ok(Target.as_fix(Toolchain.run_target(input, t.toolchain, [Run(Terraform.fmt_cmd(t, dir))])))
}

module_input = |attrs| Rule.with_attrs({ ..Rule.blank_input, pkg: "infra/live", name: "fmt", deps: [{ label: "//infra/live:live", providers: [Target.default_info(4), Terraform.module_provider({ ..Rule.blank_input, pkg: "infra/live" })] }] }, attrs)

expect
	match rule(module_input([])) {
		Ok({ actions: [], run_spec: Some({ entrypoint, toolchains: ["opentofu"], .. }), providers: [_, { name: "FixInfo", .. }], .. }) =>
			entrypoint == ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\nexec 'tofu' 'fmt' \"\$@\" 'infra/live'", "--"]
		_ => Bool.False
	}

expect
	match rule(module_input([("toolchain", String("terraform")), ("binary", String("terraform"))])) {
		Ok({ run_spec: Some({ entrypoint, toolchains: ["terraform"], .. }), .. }) =>
			entrypoint == ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\nexec 'terraform' 'fmt' \"\$@\" 'infra/live'", "--"]
		_ => Bool.False
	}

expect
	(rule(module_input([("check", Bool(Bool.True))])) == Err("attribute 'check' is gone: use the `terraform_fmt_check` rule for the check"))
		and (rule({ ..Rule.blank_input, name: "fmt" }) == Err("deps must include a terraform_module target (it provides TerraformModuleInfo)"))
