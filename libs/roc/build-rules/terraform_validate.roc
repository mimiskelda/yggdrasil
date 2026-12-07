app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Target
import pf.Terraform

declared_providers = ["DefaultInfo", "CheckInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	dir = Terraform.module_dir(input)?
	t = Terraform.tool(input)
	Ok(Terraform.cached_check(input, t, Terraform.validate_steps(t, dir), Terraform.offline_env))
}

module_input = |attrs| Rule.with_attrs({ ..Rule.blank_input, pkg: "infra/live", name: "validate", deps: [{ label: "//infra/live:live", providers: [Target.default_info(4), Terraform.module_provider({ ..Rule.blank_input, pkg: "infra/live" })] }] }, attrs)

expect {
	script = Str.join_with(
		[
			"set -eu",
			"export TMPDIR=/tmp HOME=\"\$PWD/.sindri-home\" TF_DATA_DIR=\"\$PWD/.sindri-tf-data-dir\" SINDRI_TF_NO_PLUGINS=\"\$PWD/.sindri-sindri-tf-no-plugins\"",
			"mkdir -p \"\$HOME\" \"\$TF_DATA_DIR\" \"\$SINDRI_TF_NO_PLUGINS\"",
			"sindri_offline='infra/live: init failed offline. terraform_validate runs in Sindri'\\''s sandbox without network: it supports built-in providers (such as terraform_data) and local modules, and does not download providers or remote modules.'",
			"if ! 'tofu' '-chdir=infra/live' 'init' '-backend=false' '-input=false' '-no-color' '-plugin-dir='\"\$SINDRI_TF_NO_PLUGINS\"; then printf '%s\\n' \"\$sindri_offline\" >&2; exit 1; fi",
			"'tofu' '-chdir=infra/live' 'validate' '-no-color'",
			"'printf' '%s is valid\\n' 'infra/live'",
		],
		"\n",
	)
	match rule(module_input([])) {
		Ok({ actions: [{ argv, outputs: [], toolchains: ["opentofu"], env, .. }], providers: [_, { name: "CheckInfo", .. }], .. }) =>
			(argv == ["/bin/sh", "-c", script, "--"])
				and (env.contains({ key: "PATH", value: "/usr/bin:/bin" }))
				and (env.contains({ key: "HTTPS_PROXY", value: "http://127.0.0.1:9" }))
				and (env.contains({ key: "GIT_ALLOW_PROTOCOL", value: "file" }))
		_ => Bool.False
	}
}

expect
	match rule(module_input([("toolchain", String("terraform")), ("binary", String("terraform"))])) {
		Ok({ actions: [{ argv: ["/bin/sh", "-c", script, "--"], toolchains: ["terraform"], .. }], .. }) =>
			script.contains("'terraform' '-chdir=infra/live' 'init' '-backend=false'") and script.contains("'terraform' '-chdir=infra/live' 'validate' '-no-color'")
		_ => Bool.False
	}

expect rule({ ..Rule.blank_input, name: "validate" }) == Err("deps must include a terraform_module target (it provides TerraformModuleInfo)")
