app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Target
import pf.Terraform

declared_providers = ["DefaultInfo", "CheckInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	Attr.always_checks(input, "terraform_fmt_check")?
	dir = Terraform.module_dir(input)?
	t = Terraform.tool(input)
	Ok(Terraform.cached_check(input, t, Terraform.fmt_check_steps(t, dir), []))
}

module_input = |attrs| Rule.with_attrs({ ..Rule.blank_input, pkg: "infra/live", name: "fmt-check", deps: [{ label: "//infra/live:live", providers: [Target.default_info(4), Terraform.module_provider({ ..Rule.blank_input, pkg: "infra/live" })] }] }, attrs)

expect {
	script = Str.join_with(
		[
			"set -eu",
			"export TMPDIR=/tmp HOME=\"\$PWD/.sindri-home\"",
			"mkdir -p \"\$HOME\"",
			"'tofu' 'fmt' '-check' '-diff' 'infra/live'",
			"exec 'printf' '%s is formatted\\n' 'infra/live'",
		],
		"\n",
	)
	match rule(module_input([])) {
		Ok({ actions: [{ argv, outputs: [], toolchains: ["opentofu"], env, .. }], depsets, run_spec: Some(spec), providers: [_, { name: "CheckInfo", .. }], .. }) =>
			(argv == ["/bin/sh", "-c", script, "--"])
				and (env == [{ key: "PATH", value: "/usr/bin:/bin" }])
				and (depsets == [{ direct: [], generated: [], transitive: [4] }, { direct: [], generated: [], transitive: [] }])
				and (spec.input_depset == 1)
		_ => Bool.False
	}
}

expect
	match rule(module_input([("toolchain", String("terraform")), ("binary", String("terraform"))])) {
		Ok({ actions: [{ argv: ["/bin/sh", "-c", script, "--"], toolchains: ["terraform"], .. }], .. }) => script.contains("'terraform' 'fmt' '-check' '-diff' 'infra/live'")
		_ => Bool.False
	}

expect
	(rule(module_input([("check", Bool(Bool.False))])) == Err("`terraform_fmt_check` always checks; remove `check`"))
		and (rule({ ..Rule.blank_input, name: "fmt-check" }) == Err("deps must include a terraform_module target (it provides TerraformModuleInfo)"))
