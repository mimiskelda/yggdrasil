import Action exposing [Step]
import Attr
import Cmd
import Rule exposing [Input, Output, Provider]
import Target

Terraform :: [].{

	Tool : { toolchain : Str, binary : Str }

	tool : Input -> Tool
	tool = |input| { toolchain: Attr.string_or(input, "toolchain", "opentofu"), binary: Attr.string_or(input, "binary", "tofu") }

	module_provider : Input -> Provider
	module_provider = |input| { name: provider_name, fields: [{ key: "dir", value: String(if (input.pkg.is_empty()) "." else input.pkg) }] }

	module_dir : Input -> Try(Str, Str)
	module_dir = |input| {
		dirs = Target.dep_providers(input, provider_name, decode_dir)?
		match dirs {
			[dir] => Ok(dir)
			[] => Err("deps must include a terraform_module target (it provides ${provider_name})")
			_ => Err("deps must include exactly one terraform_module target, found ${dirs.len().to_str()}")
		}
	}

	in_module : Tool, Str, Str -> Cmd
	in_module = |t, dir, subcommand| Cmd.new(t.binary).arg("-chdir=${dir}").arg(subcommand)

	fmt_cmd : Tool, Str -> Cmd
	fmt_cmd = |t, dir| Cmd.new(t.binary).arg("fmt").rest().arg(dir)

	fmt_check_steps : Tool, Str -> List(Step)
	fmt_check_steps = |t, dir| [
		Scratch(["HOME"]),
		Run(Cmd.new(t.binary).arg("fmt").flag("-check").flag("-diff").arg(dir)),
		Run(Cmd.new("printf").arg("%s is formatted\\n").arg(dir)),
	]

	Providers : [Builtin, Store(Str)]

	providers : Input -> Try(Providers, Str)
	providers = |input|
		match Attr.strict_string(input, "providers") {
			Err(Absent) => Ok(Builtin)
			Ok(name) if !name.is_empty() => Ok(Store(name))
			_ => Err("attribute 'providers' must name a plugin store declared in WORKSPACE.kdl")
		}

	validate_toolchains : Tool, Providers -> List(Str)
	validate_toolchains = |t, p|
		match p {
			Builtin => [t.toolchain]
			Store(name) => [t.toolchain, name]
		}

	Modules : [NotVendored, Vendored(Str)]

	modules : Input -> Try(Modules, Str)
	modules = |input|
		match Attr.strict_string(input, "modules") {
			Err(Absent) => Ok(NotVendored)
			Ok(value) => checked_vendor_dir("modules", value).map_ok(|v| Vendored(v))
			Err(NotAString) => Err(vendor_dir_error("modules"))
		}

	default_vendor_dir : Str
	default_vendor_dir = "terraform_modules"

	vendor_dir : Input -> Try(Str, Str)
	vendor_dir = |input|
		match Attr.strict_string(input, "dir") {
			Err(Absent) => Ok(Terraform.default_vendor_dir)
			Ok(value) => checked_vendor_dir("dir", value)
			Err(NotAString) => Err(vendor_dir_error("dir"))
		}

	vendored_path : Str, Str -> Str
	vendored_path = |dir, vendored| if (dir == ".") vendored else "${dir}/${vendored}"

	vendor_label : Str -> Str
	vendor_label = |dir| if (dir == ".") "//:modules-vendor" else "//${dir}:modules-vendor"

	validate_steps : Tool, Str -> List(Step)
	validate_steps = |t, dir| Terraform.validate_steps_from(t, dir, Builtin)

	validate_steps_from : Tool, Str, Providers -> List(Step)
	validate_steps_from = |t, dir, p| Terraform.validate_steps_with(t, dir, p, NotVendored)

	validate_steps_with : Tool, Str, Providers, Modules -> List(Step)
	validate_steps_with = |t, dir, p, m| {
		plain_init = Terraform.in_module(t, dir, "init").flag("-backend=false").flag("-input=false").flag("-no-color")
		init =
			match m {
				NotVendored => plain_init
				Vendored(_) => plain_init.flag("-get=false")
			}
		(scratch, init_cmd, hint) =
			match (p, m) {
				(Builtin, NotVendored) => (["HOME", "TF_DATA_DIR", empty_plugin_dir], builtin_init(init), offline_hint(dir))
				(Builtin, Vendored(v)) => (["HOME", "TF_DATA_DIR", empty_plugin_dir], builtin_init(init), "${dir}: init failed offline. ${builtin_sentence} ${modules_sentence(dir, v)}")
				(Store(name), NotVendored) => (["HOME", "TF_DATA_DIR"], store_init(init, name), store_hint(dir, name))
				(Store(name), Vendored(v)) => (["HOME", "TF_DATA_DIR"], store_init(init, name), "${store_hint(dir, name)} ${modules_sentence(dir, v)}")
			}
		manifest =
			match m {
				NotVendored => []
				Vendored(v) => {
					file = Cmd.shell_quote("${Terraform.vendored_path(dir, v)}/modules.json")
					[Script(["mkdir -p \"\$TF_DATA_DIR/modules\"", "[ ! -f ${file} ] || cp ${file} \"\$TF_DATA_DIR/modules/modules.json\""], [])]
				}
			}
		[Scratch(scratch)]
			.concat(manifest)
			.concat([
				Script(["if ! ${init_cmd.shell_line()}; then printf '%s\\n' \"\$sindri_offline\" >&2; exit 1; fi"], [("sindri_offline", Lit(hint))]),
				Run(Terraform.in_module(t, dir, "validate").flag("-no-color")),
				Run(Cmd.new("printf").arg("%s is valid\\n").arg(dir)),
			])
	}

	vendor_steps : Tool, Str, Str -> List(Step)
	vendor_steps = |t, dir, vendored| {
		path = Terraform.vendored_path(dir, vendored)
		q = Cmd.shell_quote(path)
		rewrite = "s/\"Dir\":\"\\/[^\"]*\\/sindri-tf-data\\/modules\\//\"Dir\":\"${Str.join_with(vendored.split_on("/"), "\\/")}\\//g"
		[
			TempDir("sindri_tmp"),
			Script(
				[
					"sindri_tmp=\"\$(cd \"\$sindri_tmp\" && pwd -P)\"",
					"export TF_DATA_DIR=\"\$sindri_tmp/sindri-tf-data\"",
					"${Terraform.in_module(t, dir, "get").rest().shell_line()} >&2",
					"sindri_m=\"\$TF_DATA_DIR/modules\"",
					"find \"\$sindri_m\" -name '.*' -prune -exec rm -rf {} +",
					"sindri_links=\"\$(cd \"\$sindri_m\" && find . -type l)\"",
					"if [ -n \"\$sindri_links\" ]; then",
					"  printf '%s: left unchanged: the downloaded modules hold symbolic links, and a vendored link would make Sindri read files outside the tree:\\n%s\\n' ${q} \"\$sindri_links\" >&2",
					"  exit 1",
					"fi",
					"sindri_json=\"\$(sed ${Cmd.shell_quote(rewrite)} \"\$sindri_m/modules.json\")\"",
					"printf '%s\\n' \"\$sindri_json\" >\"\$sindri_m/modules.json\"",
					"sindri_n=\"\$(tr '{' '\\n' <\"\$sindri_m/modules.json\" | grep -c ${Cmd.shell_quote("\"Dir\":\"${vendored}/")} || :)\"",
					"if [ \"\${SINDRI_DRY_RUN:-}\" = 1 ]; then",
					"  printf '%s: sindri run --dry-run: would vendor %s module(s); left unchanged\\n' ${q} \"\$sindri_n\" >&2",
					"  exit 0",
					"fi",
					"sindri_parent=\"\$(dirname ${q})\"",
					"mkdir -p \"\$sindri_parent\"",
					"sindri_stage=\"\$(mktemp -d \"\$sindri_parent/.sindri-vendor.XXXXXX\")\"",
					"trap 'rm -rf \"\$sindri_tmp\" \"\$sindri_stage\"' EXIT",
					"mv \"\$sindri_m\" \"\$sindri_stage/modules\"",
					"rm -rf ${q}",
					"mv \"\$sindri_stage/modules\" ${q}",
					"printf '%s: vendored %s module(s); commit it\\n' ${q} \"\$sindri_n\"",
				],
				[],
			),
		]
	}

	vendor_target : Input -> Try(Output, Str)
	vendor_target = |input| {
		dir = Terraform.module_dir(input)?
		vendored = Terraform.vendor_dir(input)?
		t = Terraform.tool(input)
		out = Target.run_target(
			input,
			{
				entrypoint: Action.render(Terraform.vendor_steps(t, dir, vendored), Workspace),
				pass_through_env: ["*"],
				externals: [],
				toolchains: [t.toolchain],
			},
		)
		Ok(Target.with_marker(out, "PublishInfo"))
	}

	offline_env : List(Rule.EnvVar)
	offline_env = [
		{ key: "TF_IN_AUTOMATION", value: "1" },
		{ key: "TF_INPUT", value: "0" },
		{ key: "CHECKPOINT_DISABLE", value: "1" },
		{ key: "TF_REGISTRY_DISCOVERY_RETRY", value: "0" },
		{ key: "HTTPS_PROXY", value: "http://127.0.0.1:9" },
		{ key: "HTTP_PROXY", value: "http://127.0.0.1:9" },
		{ key: "NO_PROXY", value: "" },
		{ key: "GIT_ALLOW_PROTOCOL", value: "none" },
	]

	cached_check : Input, Tool, List(Step), List(Rule.EnvVar) -> Output
	cached_check = |input, t, steps, env| Terraform.cached_check_with(input, [t.toolchain], steps, env)

	cached_check_with : Input, List(Str), List(Step), List(Rule.EnvVar) -> Output
	cached_check_with = |input, toolchains, steps, env| {
		action = env.fold(Action.new(0).steps(steps).toolchains(toolchains), |a, e| a.env(e.key, e.value)).build()
		Target.as_check({
			depsets: [Target.inputs_depset(input), { direct: [], generated: [], transitive: [] }],
			actions: [action],
			run_spec: Some({ entrypoint: Action.render([], Workspace), pass_through_env: ["PATH", "HOME", "TMPDIR"], input_depset: 1, toolchains: [], exec: Any }),
			providers: [Target.default_info(1)],
			externals: [],
		})
	}

	Change : [Plan, Apply, Destroy]

	change_steps : Tool, Str, Change -> List(Step)
	change_steps = |t, dir, change| {
		plan = Terraform.in_module(t, dir, "plan")
		init = RunToStderr(Terraform.in_module(t, dir, "init"))
		match change {
			Plan => [init, Run(plan.rest())]
			Apply => [init, plan_on_dry_run(plan, Terraform.in_module(t, dir, "apply"))]
			Destroy => [init, plan_on_dry_run(plan.flag("-destroy"), Terraform.in_module(t, dir, "destroy"))]
		}
	}

	change_target : Input, Change -> Try(Output, Str)
	change_target = |input, change| {
		dir = Terraform.module_dir(input)?
		t = Terraform.tool(input)
		out = Target.run_target(
			input,
			{
				entrypoint: Action.render(Terraform.change_steps(t, dir, change), Workspace),
				pass_through_env: ["*"],
				externals: [],
				toolchains: [t.toolchain],
			},
		)
		Ok(if (change == Plan) out else Target.with_marker(out, "PublishInfo"))
	}
}

provider_name : Str
provider_name = "TerraformModuleInfo"

empty_plugin_dir : Str
empty_plugin_dir = "SINDRI_TF_NO_PLUGINS"

builtin_init : Cmd -> Cmd
builtin_init = |init| init.args([OptEq("-plugin-dir", Env(empty_plugin_dir))])

store_init : Cmd, Str -> Cmd
store_init = |init, name| init.flag("-lockfile=readonly").args([OptEq("-plugin-dir", Toolchain(name))])

builtin_sentence : Str
builtin_sentence = "terraform_validate runs in Sindri's sandbox without network: it supports built-in providers (such as terraform_data) and does not download providers."

modules_sentence : Str, Str -> Str
modules_sentence = |dir, vendored| "It takes the module's remote modules from ${Terraform.vendored_path(dir, vendored)}, vendored by `sindri run ${Terraform.vendor_label(dir)}`; when tofu reports a module not installed or changed requirements, run it and commit the result."

checked_vendor_dir : Str, Str -> Try(Str, Str)
checked_vendor_dir = |key, value| {
	ok_byte = |b| (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '.' or b == '_' or b == '-' or b == '/'
	ok_part = |part| !part.is_empty() and !part.starts_with(".") and part != "node_modules" and part != "sindri-out"
	if value.to_utf8().all(ok_byte) and value.split_on("/").all(ok_part) {
		Ok(value)
	} else {
		Err("${vendor_dir_error(key)}, got '${value}'")
	}
}

vendor_dir_error : Str -> Str
vendor_dir_error = |key| "attribute '${key}' must be a relative path inside the module directory: letters, digits, '.', '_', '-' and '/', with no empty components, none starting with '.' and none named node_modules or sindri-out, which Sindri skips"

offline_hint : Str -> Str
offline_hint = |dir| "${dir}: init failed offline. terraform_validate runs in Sindri's sandbox without network: it supports built-in providers (such as terraform_data) and local modules, and does not download providers or remote modules."

store_hint : Str, Str -> Str
store_hint = |dir, name| "${dir}: init failed offline. terraform_validate takes the module's providers from the store \"${name}\" (the lock file pinned in WORKSPACE.kdl); a lock that no longer matches required_providers must be updated with tofu init -upgrade or tofu providers lock and committed."

plan_on_dry_run : Cmd, Cmd -> Step
plan_on_dry_run = |plan, change|
	Script(
		[
			"if [ \"\${SINDRI_DRY_RUN:-}\" = 1 ]; then",
			"  printf '%s\\n' 'sindri run --dry-run: planning only' >&2",
			"  for sindri_a in \"\$@\"; do",
			"    shift",
			"    case \"\$sindri_a\" in -auto-approve | -auto-approve=* | --auto-approve | --auto-approve=*) ;; *) set -- \"\$@\" \"\$sindri_a\" ;; esac",
			"  done",
			"  ${plan.rest().exec_line()}",
			"fi",
			change.rest().exec_line(),
		],
		[],
	)

decode_dir : Provider -> Try(Str, [Malformed])
decode_dir = |p|
	match Target.provider_field(p, "dir") {
		Ok(String(dir)) => Ok(dir)
		_ => Err(Malformed)
	}

module_dep = |label, dir| { label, providers: [Target.default_info(4), { name: provider_name, fields: [{ key: "dir", value: String(dir) }] }] }

expect {
	dir_of = |deps| Terraform.module_dir({ ..Rule.blank_input, deps })
	(dir_of([{ label: "//:other", providers: [Target.default_info(1)] }, module_dep("//infra/live:live", "infra/live")]) == Ok("infra/live"))
		and (dir_of([]) == Err("deps must include a terraform_module target (it provides TerraformModuleInfo)"))
		and (dir_of([module_dep("//a:a", "a"), module_dep("//b:b", "b")]) == Err("deps must include exactly one terraform_module target, found 2"))
		and (dir_of([{ label: "//a:bad", providers: [{ name: "TerraformModuleInfo", fields: [] }] }]) == Err("dep //a:bad has a malformed TerraformModuleInfo provider"))
}

expect
	(Terraform.module_provider({ ..Rule.blank_input, pkg: "" }) == { name: "TerraformModuleInfo", fields: [{ key: "dir", value: String(".") }] })
		and (Terraform.module_provider({ ..Rule.blank_input, pkg: "infra/live" }) == { name: "TerraformModuleInfo", fields: [{ key: "dir", value: String("infra/live") }] })

expect {
	tf = Terraform.tool(Rule.with_attrs(Rule.blank_input, [("toolchain", String("terraform")), ("binary", String("terraform"))]))
	(Terraform.tool(Rule.blank_input) == { toolchain: "opentofu", binary: "tofu" })
		and (tf == { toolchain: "terraform", binary: "terraform" })
		and (Terraform.fmt_cmd(tf, "infra/live").render() == ["terraform", "fmt", "\$@", "infra/live"])
		and (Terraform.in_module(tf, "infra/live", "plan").render() == ["terraform", "-chdir=infra/live", "plan"])
}
