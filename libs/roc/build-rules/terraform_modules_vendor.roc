app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Target
import pf.Terraform

declared_providers = ["DefaultInfo", "PublishInfo"]

rule : Input -> Try(Output, Str)
rule = |input| Terraform.vendor_target(input)

module_input = |pkg, attrs| Rule.with_attrs({ ..Rule.blank_input, pkg, name: "modules-vendor", deps: [{ label: "//${pkg}:mod", providers: [Target.default_info(4), Terraform.module_provider({ ..Rule.blank_input, pkg })] }] }, attrs)

script_of = |result|
	match Rule.run_spec_of(result) {
		Ok({ entrypoint: ["/bin/sh", "-c", script, "--"], .. }) => script
		_ => ""
	}

expected = |binary, chdir, path, rewrite, marker|
	Str.join_with(
		[
			"set -eu",
			"cd \"\$SINDRI_WORKSPACE_ROOT\"",
			"sindri_tmp=\"\$(mktemp -d \"\${TMPDIR:-/tmp}/sindri.XXXXXX\")\"",
			"trap 'rm -rf \"\$sindri_tmp\"' EXIT",
			"sindri_tmp=\"\$(cd \"\$sindri_tmp\" && pwd -P)\"",
			"export TF_DATA_DIR=\"\$sindri_tmp/sindri-tf-data\"",
			"'${binary}' '-chdir=${chdir}' 'get' \"\$@\" >&2",
			"sindri_m=\"\$TF_DATA_DIR/modules\"",
			"find \"\$sindri_m\" -name '.*' -prune -exec rm -rf {} +",
			"sindri_links=\"\$(cd \"\$sindri_m\" && find . -type l)\"",
			"if [ -n \"\$sindri_links\" ]; then",
			"  printf '%s: left unchanged: the downloaded modules hold symbolic links, and a vendored link would make Sindri read files outside the tree:\\n%s\\n' '${path}' \"\$sindri_links\" >&2",
			"  exit 1",
			"fi",
			"sindri_json=\"\$(sed '${rewrite}' \"\$sindri_m/modules.json\")\"",
			"printf '%s\\n' \"\$sindri_json\" >\"\$sindri_m/modules.json\"",
			"sindri_n=\"\$(tr '{' '\\n' <\"\$sindri_m/modules.json\" | grep -c '${marker}' || :)\"",
			"if [ \"\${SINDRI_DRY_RUN:-}\" = 1 ]; then",
			"  printf '%s: sindri run --dry-run: would vendor %s module(s); left unchanged\\n' '${path}' \"\$sindri_n\" >&2",
			"  exit 0",
			"fi",
			"sindri_parent=\"\$(dirname '${path}')\"",
			"mkdir -p \"\$sindri_parent\"",
			"sindri_stage=\"\$(mktemp -d \"\$sindri_parent/.sindri-vendor.XXXXXX\")\"",
			"trap 'rm -rf \"\$sindri_tmp\" \"\$sindri_stage\"' EXIT",
			"mv \"\$sindri_m\" \"\$sindri_stage/modules\"",
			"rm -rf '${path}'",
			"mv \"\$sindri_stage/modules\" '${path}'",
			"printf '%s: vendored %s module(s); commit it\\n' '${path}' \"\$sindri_n\"",
		],
		"\n",
	)

expect
	match rule(module_input("infra/live", [])) {
		Ok({ actions: [], run_spec: Some({ pass_through_env: ["*"], toolchains: ["opentofu"], .. }), providers: [_, { name: "PublishInfo", .. }], .. }) => Bool.True
		_ => Bool.False
	}

expect
	script_of(rule(module_input("infra/live", [])))
		== expected("tofu", "infra/live", "infra/live/terraform_modules", "s/\"Dir\":\"\\/[^\"]*\\/sindri-tf-data\\/modules\\//\"Dir\":\"terraform_modules\\//g", "\"Dir\":\"terraform_modules/")

expect
	script_of(rule(module_input("", [("dir", String("vendor/tf")), ("toolchain", String("terraform")), ("binary", String("terraform"))])))
		== expected("terraform", ".", "vendor/tf", "s/\"Dir\":\"\\/[^\"]*\\/sindri-tf-data\\/modules\\//\"Dir\":\"vendor\\/tf\\//g", "\"Dir\":\"vendor/tf/")

expect
	match rule(module_input("infra/live", [("toolchain", String("terraform"))])) {
		Ok({ run_spec: Some({ toolchains: ["terraform"], .. }), .. }) => Bool.True
		_ => Bool.False
	}

expect {
	bad = |value| Err("attribute 'dir' must be a relative path inside the module directory: letters, digits, '.', '_', '-' and '/', with no empty components, none starting with '.' and none named node_modules or sindri-out, which Sindri skips, got '${value}'")
	["", "/abs", "..", "a/../b", "a//b", ".", "a/./b", "a/", "it's", ".vendor", "a/.b", "node_modules", "a/sindri-out/b"].all(|value| rule(module_input("infra/live", [("dir", String(value))])) == bad(value))
		and (rule(module_input("infra/live", [("dir", Bool(Bool.True))])) == Err("attribute 'dir' must be a relative path inside the module directory: letters, digits, '.', '_', '-' and '/', with no empty components, none starting with '.' and none named node_modules or sindri-out, which Sindri skips"))
		and (rule(module_input("infra/live", [("dir", String("v.1/node_modules_x/sindri-out-2"))])) != bad("v.1/node_modules_x/sindri-out-2"))
}

expect rule({ ..Rule.blank_input, name: "modules-vendor" }) == Err("deps must include a terraform_module target (it provides TerraformModuleInfo)")
