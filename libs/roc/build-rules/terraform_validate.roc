app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Target
import pf.Terraform

declared_providers = ["DefaultInfo", "CheckInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	dir = Terraform.module_dir(input)?
	t = Terraform.tool(input)
	p = Terraform.providers(input)?
	m = Terraform.modules(input)?
	Ok(Terraform.cached_check_with(input, Terraform.validate_toolchains(t, p), Terraform.validate_steps_with(t, dir, p, m), Terraform.offline_env))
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
				and (env.contains({ key: "GIT_ALLOW_PROTOCOL", value: "none" }))
		_ => Bool.False
	}
}

expect
	match rule(module_input([("toolchain", String("terraform")), ("binary", String("terraform"))])) {
		Ok({ actions: [{ argv: ["/bin/sh", "-c", script, "--"], toolchains: ["terraform"], .. }], .. }) =>
			script.contains("'terraform' '-chdir=infra/live' 'init' '-backend=false'") and script.contains("'terraform' '-chdir=infra/live' 'validate' '-no-color'")
		_ => Bool.False
	}

expect {
	script = Str.join_with(
		[
			"set -eu",
			"export TMPDIR=/tmp HOME=\"\$PWD/.sindri-home\" TF_DATA_DIR=\"\$PWD/.sindri-tf-data-dir\"",
			"mkdir -p \"\$HOME\" \"\$TF_DATA_DIR\"",
			"sindri_offline='infra/live: init failed offline. terraform_validate takes the module'\\''s providers from the store \"tf_live\" (the lock file pinned in WORKSPACE.kdl); a lock that no longer matches required_providers must be updated with tofu init -upgrade or tofu providers lock and committed.'",
			"if ! 'tofu' '-chdir=infra/live' 'init' '-backend=false' '-input=false' '-no-color' '-lockfile=readonly' '-plugin-dir='\"\$SINDRI_TOOLCHAIN_TF_LIVE\"; then printf '%s\\n' \"\$sindri_offline\" >&2; exit 1; fi",
			"'tofu' '-chdir=infra/live' 'validate' '-no-color'",
			"'printf' '%s is valid\\n' 'infra/live'",
		],
		"\n",
	)
	match rule(module_input([("providers", String("tf_live"))])) {
		Ok({ actions: [{ argv, toolchains, env, .. }], providers: [_, { name: "CheckInfo", .. }], .. }) =>
			(argv == ["/bin/sh", "-c", script, "--"])
				and (toolchains == ["opentofu", "tf_live"])
				and (env.contains({ key: "HTTPS_PROXY", value: "http://127.0.0.1:9" }))
		_ => Bool.False
	}
}

expect
	match rule(module_input([("providers", String("tf_live")), ("toolchain", String("terraform")), ("binary", String("terraform"))])) {
		Ok({ actions: [{ argv: ["/bin/sh", "-c", script, "--"], toolchains: ["terraform", "tf_live"], .. }], .. }) =>
			script.contains("'terraform' '-chdir=infra/live' 'init' '-backend=false' '-input=false' '-no-color' '-lockfile=readonly' '-plugin-dir='\"\$SINDRI_TOOLCHAIN_TF_LIVE\"")
		_ => Bool.False
	}

expect {
	bad = Err("attribute 'providers' must name a plugin store declared in WORKSPACE.kdl")
	(rule(module_input([("providers", String(""))])) == bad) and (rule(module_input([("providers", Bool(Bool.True))])) == bad)
}

root_input = |attrs| Rule.with_attrs({ ..Rule.blank_input, pkg: "", name: "validate", deps: [{ label: "//:root", providers: [Target.default_info(4), Terraform.module_provider(Rule.blank_input)] }] }, attrs)

script_of = |result|
	match result {
		Ok({ actions: [{ argv: ["/bin/sh", "-c", script, "--"], .. }], .. }) => script
		_ => ""
	}

expect {
	script = Str.join_with(
		[
			"set -eu",
			"export TMPDIR=/tmp HOME=\"\$PWD/.sindri-home\" TF_DATA_DIR=\"\$PWD/.sindri-tf-data-dir\" SINDRI_TF_NO_PLUGINS=\"\$PWD/.sindri-sindri-tf-no-plugins\"",
			"mkdir -p \"\$HOME\" \"\$TF_DATA_DIR\" \"\$SINDRI_TF_NO_PLUGINS\"",
			"mkdir -p \"\$TF_DATA_DIR/modules\"",
			"[ ! -f 'infra/live/terraform_modules/modules.json' ] || cp 'infra/live/terraform_modules/modules.json' \"\$TF_DATA_DIR/modules/modules.json\"",
			"sindri_offline='infra/live: init failed offline. terraform_validate runs in Sindri'\\''s sandbox without network: it supports built-in providers (such as terraform_data) and does not download providers. It takes the module'\\''s remote modules from infra/live/terraform_modules, vendored by `sindri run //infra/live:modules-vendor`; when tofu reports a module not installed or changed requirements, run it and commit the result.'",
			"if ! 'tofu' '-chdir=infra/live' 'init' '-backend=false' '-input=false' '-no-color' '-get=false' '-plugin-dir='\"\$SINDRI_TF_NO_PLUGINS\"; then printf '%s\\n' \"\$sindri_offline\" >&2; exit 1; fi",
			"'tofu' '-chdir=infra/live' 'validate' '-no-color'",
			"'printf' '%s is valid\\n' 'infra/live'",
		],
		"\n",
	)
	match rule(module_input([("modules", String("terraform_modules"))])) {
		Ok({ actions: [{ argv, toolchains: ["opentofu"], env, .. }], providers: [_, { name: "CheckInfo", .. }], .. }) =>
			(argv == ["/bin/sh", "-c", script, "--"]) and env.contains({ key: "GIT_ALLOW_PROTOCOL", value: "none" })
		_ => Bool.False
	}
}

expect {
	script = script_of(rule(module_input([("providers", String("tf_live")), ("modules", String("vendor/tf"))])))
	script.contains("'tofu' '-chdir=infra/live' 'init' '-backend=false' '-input=false' '-no-color' '-get=false' '-lockfile=readonly' '-plugin-dir='\"\$SINDRI_TOOLCHAIN_TF_LIVE\"")
		and script.contains("[ ! -f 'infra/live/vendor/tf/modules.json' ] || cp 'infra/live/vendor/tf/modules.json' \"\$TF_DATA_DIR/modules/modules.json\"")
		and script.contains("sindri_offline='infra/live: init failed offline. terraform_validate takes the module'\\''s providers from the store \"tf_live\" (the lock file pinned in WORKSPACE.kdl); a lock that no longer matches required_providers must be updated with tofu init -upgrade or tofu providers lock and committed. It takes the module'\\''s remote modules from infra/live/vendor/tf, vendored by `sindri run //infra/live:modules-vendor`;")
}

expect {
	script = script_of(rule(root_input([("modules", String("terraform_modules"))])))
	script.contains("[ ! -f 'terraform_modules/modules.json' ] || cp 'terraform_modules/modules.json' ")
		and script.contains("'tofu' '-chdir=.' 'init'")
		and script.contains("sindri_offline='.: init failed offline.")
		and script.contains("remote modules from terraform_modules, vendored by `sindri run //:modules-vendor`;")
}

expect {
	bad = |value| Err("attribute 'modules' must be a relative path inside the module directory: letters, digits, '.', '_', '-' and '/', with no empty components, none starting with '.' and none named node_modules or sindri-out, which Sindri skips, got '${value}'")
	["", "/abs", "../up", "a/../b", "a//b", "./a", "a/", "a b", "a|b", ".modules", "a/.b", "node_modules/x", "sindri-out"].all(|value| rule(module_input([("modules", String(value))])) == bad(value))
		and (rule(module_input([("modules", Bool(Bool.True))])) == Err("attribute 'modules' must be a relative path inside the module directory: letters, digits, '.', '_', '-' and '/', with no empty components, none starting with '.' and none named node_modules or sindri-out, which Sindri skips"))
}

expect rule({ ..Rule.blank_input, name: "validate" }) == Err("deps must include a terraform_module target (it provides TerraformModuleInfo)")
