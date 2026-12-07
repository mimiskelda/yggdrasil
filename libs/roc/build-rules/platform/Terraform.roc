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

	validate_steps : Tool, Str -> List(Step)
	validate_steps = |t, dir| {
		init = Terraform.in_module(t, dir, "init").flag("-backend=false").flag("-input=false").flag("-no-color").args([OptEq("-plugin-dir", Env(empty_plugin_dir))])
		[
			Scratch(["HOME", "TF_DATA_DIR", empty_plugin_dir]),
			Script(["if ! ${init.shell_line()}; then printf '%s\\n' \"\$sindri_offline\" >&2; exit 1; fi"], [("sindri_offline", Lit(offline_hint(dir)))]),
			Run(Terraform.in_module(t, dir, "validate").flag("-no-color")),
			Run(Cmd.new("printf").arg("%s is valid\\n").arg(dir)),
		]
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
	cached_check = |input, t, steps, env| {
		action = env.fold(Action.new(0).steps(steps).toolchains([t.toolchain]), |a, e| a.env(e.key, e.value)).build()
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

offline_hint : Str -> Str
offline_hint = |dir| "${dir}: init failed offline. terraform_validate runs in Sindri's sandbox without network: it supports built-in providers (such as terraform_data) and local modules, and does not download providers or remote modules."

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
