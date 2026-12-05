import Action
import Rule exposing [Input, Output, Provider]
import Target

Exec :: [].{

	ExecInfo : { path : Str }

	Step : { steps : List(Action.Step), pass_through_env : List(Str), toolchains : List(Str) }

	provider : ExecInfo -> Provider
	provider = |info| { name: provider_name, fields: [{ key: "path", value: String(info.path) }] }

	add_provider : Output, ExecInfo -> Output
	add_provider = |out, info| { ..out, providers: out.providers.append(Exec.provider(info)) }

	from_deps : Input -> Try(ExecInfo, Str)
	from_deps = |input| {
		paths = Target.dep_providers(input, provider_name, decode_path)?
		match paths {
			[] => Err("deps must include a target that provides ${provider_name} (for example a bun_compile target)")
			[first, ..] =>
				match paths.find_first(|p| p != first) {
					Ok(other) => Err("deps provide different executables: '${first}' and '${other}'")
					Err(_) => Ok({ path: first })
				}
		}
	}

	run_step : Input, ExecInfo, Step -> Output
	run_step = |input, info, step|
		Target.run_target(
			input,
			{
				entrypoint: Action.render(step.steps, Workspace),
				pass_through_env: step.pass_through_env,
				externals: [],
				toolchains: step.toolchains,
			},
		)
			|> Exec.add_provider(info)
}

provider_name : Str
provider_name = "ExecutableInfo"

decode_path : Provider -> Try(Str, [Malformed])
decode_path = |p|
	match Target.provider_field(p, "path") {
		Ok(String(path)) => Ok(path)
		_ => Err(Malformed)
	}

exec_dep = |label, path| { label, providers: [Target.default_info(3), Exec.provider({ path: path })] }

with_deps = |deps| { ..Rule.blank_input, deps }

expect {
	source = { label: "//a:src", providers: [Target.default_info(4)] }
	malformed = { label: "//a:bad", providers: [{ name: "ExecutableInfo", fields: [{ key: "path", value: Integer(1) }] }] }
	(Exec.from_deps(with_deps([exec_dep("//a:one", "dist/0123456789ab_a"), source, exec_dep("//a:two", "dist/0123456789ab_a")])) == Ok({ path: "dist/0123456789ab_a" }))
		and (Exec.from_deps(with_deps([exec_dep("//a:one", "dist/0123456789ab_a"), exec_dep("//b:two", "dist/0123456789ab_b")])) == Err("deps provide different executables: 'dist/0123456789ab_a' and 'dist/0123456789ab_b'"))
		and (Exec.from_deps(with_deps([source])) == Err("deps must include a target that provides ExecutableInfo (for example a bun_compile target)"))
		and (Exec.from_deps(with_deps([malformed])) == Err("dep //a:bad has a malformed ExecutableInfo provider"))
}

expect
	Exec.run_step({ ..Rule.blank_input, src_artifact_ids: [5], srcs: ["s"] }, { path: "dist/app" }, { steps: [Script(["check \"\$X\""], [("X", Lit("it's \$a"))])], pass_through_env: ["PATH", "HOME"], toolchains: ["bun"] })
		== {
			depsets: [{ direct: [5], generated: [], transitive: [] }],
			actions: [],
			run_spec: Some({ entrypoint: ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\nX='it'\\''s \$a'\ncheck \"\$X\"", "--"], pass_through_env: ["PATH", "HOME"], input_depset: 0, toolchains: ["bun"], exec: Any }),
			providers: [Target.default_info(0), Exec.provider({ path: "dist/app" })],
			externals: [],
		}
