app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Target
import pf.Terraform

declared_providers = ["DefaultInfo"]

rule : Input -> Try(Output, Str)
rule = |input| Terraform.change_target(input, Plan)

module_input = |attrs| Rule.with_attrs({ ..Rule.blank_input, pkg: "infra/live", name: "plan", deps: [{ label: "//infra/live:live", providers: [Target.default_info(4), Terraform.module_provider({ ..Rule.blank_input, pkg: "infra/live" })] }] }, attrs)

script_of = |result|
	match Rule.run_spec_of(result) {
		Ok({ entrypoint: ["/bin/sh", "-c", script, "--"], .. }) => script
		_ => ""
	}

expect
	match rule(module_input([])) {
		Ok({ actions: [], run_spec: Some({ pass_through_env: ["*"], toolchains: ["opentofu"], .. }), providers: [_], .. }) => Bool.True
		_ => Bool.False
	}

expect
	script_of(rule(module_input([])))
		== "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'tofu' '-chdir=infra/live' 'init' >&2\nexec 'tofu' '-chdir=infra/live' 'plan' \"\$@\""

expect
	script_of(rule(module_input([("toolchain", String("terraform")), ("binary", String("terraform"))])))
		== "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'terraform' '-chdir=infra/live' 'init' >&2\nexec 'terraform' '-chdir=infra/live' 'plan' \"\$@\""

expect rule({ ..Rule.blank_input, name: "plan" }) == Err("deps must include a terraform_module target (it provides TerraformModuleInfo)")
