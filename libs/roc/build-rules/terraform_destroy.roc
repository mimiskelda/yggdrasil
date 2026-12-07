app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Target
import pf.Terraform

declared_providers = ["DefaultInfo", "PublishInfo"]

rule : Input -> Try(Output, Str)
rule = |input| Terraform.change_target(input, Destroy)

module_input = |attrs| Rule.with_attrs({ ..Rule.blank_input, pkg: "infra/live", name: "destroy", deps: [{ label: "//infra/live:live", providers: [Target.default_info(4), Terraform.module_provider({ ..Rule.blank_input, pkg: "infra/live" })] }] }, attrs)

script_of = |result|
	match Rule.run_spec_of(result) {
		Ok({ entrypoint: ["/bin/sh", "-c", script, "--"], .. }) => script
		_ => ""
	}

dry_run = |binary, plan|
	[
		"if [ \"\${SINDRI_DRY_RUN:-}\" = 1 ]; then",
		"  printf '%s\\n' 'sindri run --dry-run: planning only' >&2",
		"  for sindri_a in \"\$@\"; do",
		"    shift",
		"    case \"\$sindri_a\" in -auto-approve | -auto-approve=* | --auto-approve | --auto-approve=*) ;; *) set -- \"\$@\" \"\$sindri_a\" ;; esac",
		"  done",
		"  exec '${binary}' '-chdir=infra/live' ${plan} \"\$@\"",
		"fi",
	]

expected = |binary|
	Str.join_with(
		["set -eu", "cd \"\$SINDRI_WORKSPACE_ROOT\"", "'${binary}' '-chdir=infra/live' 'init' >&2"]
			.concat(dry_run(binary, "'plan' '-destroy'"))
			.append("exec '${binary}' '-chdir=infra/live' 'destroy' \"\$@\""),
		"\n",
	)

expect
	match rule(module_input([])) {
		Ok({ actions: [], run_spec: Some({ pass_through_env: ["*"], toolchains: ["opentofu"], .. }), providers: [_, { name: "PublishInfo", .. }], .. }) => Bool.True
		_ => Bool.False
	}

expect script_of(rule(module_input([]))) == expected("tofu")

expect script_of(rule(module_input([("toolchain", String("terraform")), ("binary", String("terraform"))]))) == expected("terraform")

expect rule({ ..Rule.blank_input, name: "destroy" }) == Err("deps must include a terraform_module target (it provides TerraformModuleInfo)")
