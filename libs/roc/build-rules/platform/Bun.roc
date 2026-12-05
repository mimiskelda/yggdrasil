
import Action exposing [Step]
import Cmd
import Rule exposing [Input, Output]
import Attr
import Target

Bun :: [].{

	toolchains : List(Str)
	toolchains = ["bun"]

	package_store : Str
	package_store = "bun_packages"

	pass_through_env : List(Str)
	pass_through_env = ["PATH", "HOME", "TMPDIR", "TERM", "NO_COLOR", "FORCE_COLOR", "BUN_*"]

	workspace_install : Step
	workspace_install = RunToStderr(Cmd.new("bun").arg("install").flag("--frozen-lockfile"))

	run_target : Input, { steps : List(Step), extra_env : List(Str) } -> Output
	run_target = |input, spec| Bun.run_target_with_toolchains(input, spec, [])

	run_target_with_toolchains : Input, { steps : List(Step), extra_env : List(Str) }, List(Str) -> Output
	run_target_with_toolchains = |input, spec, extra_toolchains|
		Target.run_target(
			input,
			{
				entrypoint: Action.render([Bun.workspace_install].concat(spec.steps), Workspace),
				pass_through_env: Bun.pass_through_env.concat(spec.extra_env),
				externals: [],
				toolchains: Bun.toolchains.concat(extra_toolchains),
			},
		)

	script_or_entry_target : Input -> Try(Output, Str)
	script_or_entry_target = |input| Bun.script_or_entry_target_with(input, [])

	script_or_entry_target_with : Input, List(Step) -> Try(Output, Str)
	script_or_entry_target_with = |input, first_steps| {
		extra_env = Attr.optional_string_list(input, "pass_through_env")?
		extra_toolchains = Attr.optional_string_list(input, "toolchains")?
		steps = Bun.script_or_entry_steps(input)?
		Ok(Bun.run_target_with_toolchains(input, { steps: first_steps.concat(steps), extra_env }, extra_toolchains))
	}

	script_or_entry_steps : Input -> Try(List(Step), Str)
	script_or_entry_steps = |input| {
		build =
			match Attr.strict_string(input, "package_name") {
				Ok(name) => [RunToStderr(Cmd.new("bun").arg("run").opt("--filter", "${name}^...").flag("--if-present").arg("build"))]
				Err(Absent) => []
				Err(NotAString) => return Err("attribute 'package_name' must be a string")
			}
		run =
			match (Attr.string(input, "script"), Attr.string(input, "entry_point")) {
				(Ok(name), _) => Cmd.new("bun").arg("run").arg(name).in_dir(input.pkg)
				(_, Ok(entry)) => Cmd.new("bun").input(Target.workspace_path(input, entry))
				_ => Cmd.new("bun")
			}
		Ok(build.append(Run(run.rest())))
	}

	script_target : Input, Str, List(Str) -> Output
	script_target = |input, script, args|
		Target.run_target(
			input,
			{
				entrypoint: Action.render([Run(Cmd.new("bun").input(script).args(args.map(|a| Lit(a))).rest())], Workspace),
				pass_through_env: Bun.pass_through_env,
				externals: [],
				toolchains: Bun.toolchains,
			},
		)

	cached_target : Input, { steps : List(Step), install : Bool, extra_outputs : List(Str) } -> Output
	cached_target = |input, spec| {
		action =
			Action.new(0)
				.steps(Bun.action_prelude(spec.install))
				.steps(spec.steps)
				.toolchains(if (spec.install) Bun.toolchains.append(Bun.package_store) else Bun.toolchains)
				.extra_outputs(spec.extra_outputs)
				.build()
		copy = if (action.outputs.is_empty()) [] else [CopyToWorkspace(action.outputs)]
		replay = copy.concat([StopUnlessArgs, Bun.workspace_install]).concat(spec.steps)
		{
			depsets: [Target.inputs_depset(input), { direct: [], generated: action.outputs, transitive: [] }],
			actions: [action],
			run_spec: Some({
				entrypoint: Action.render(replay, Workspace),
				pass_through_env: Bun.pass_through_env,
				input_depset: 1,
				toolchains: Bun.toolchains,
				exec: Any,
			}),
			providers: [Target.default_info(1)],
			externals: [],
		}
	}

	action_prelude : Bool -> List(Step)
	action_prelude = |install|
		[
			Scratch(["HOME"]),
			RequireFiles(["package.json", "bun.lock", "bunfig.toml"], "add //:bun-workspace to this target's deps"),
		].concat(if (install) [BunOfflineInstall] else [])

	type_check : List(Str) -> List(Step)
	type_check = |tsconfigs| {
		check = Cmd.new("bun").arg("check").flag("--build").flag("-p")
		tsconfigs.map(|t| Run(check.input(t))).append(RunEach(check, [Rest]))
	}

	tsconfig_args : Input -> Try(List(Str), Str)
	tsconfig_args = |input| {
		tsconfigs = Attr.optional_string_list(input, "tsconfigs")?
		Ok(if (tsconfigs.is_empty()) ["tsconfig.json"] else tsconfigs)
	}

	paths_or_root : Input -> Try(List(Str), Str)
	paths_or_root = |input| {
		paths = Attr.optional_string_list(input, "paths")?
		Ok(if (paths.is_empty()) ["."] else paths)
	}

	workspace_check : Input, List(Step) -> Output
	workspace_check = |input, steps| Target.as_workspace(Target.as_check(Bun.run_target(input, { steps, extra_env: [] })))

	hermetic : Input -> Try(Bool, Str)
	hermetic = |input| Attr.bool_or(input, "hermetic", Bool.True)

	cached_or_run : Input, Bool, { steps : List(Step), install : Bool, extra_outputs : List(Str), extra_env : List(Str) } -> Output
	cached_or_run = |input, cached, spec|
		if cached {
			Bun.cached_target(input, { steps: spec.steps, install: spec.install, extra_outputs: spec.extra_outputs })
		} else {
			Bun.run_target(input, { steps: spec.steps, extra_env: spec.extra_env })
		}

	commands_of : Try(Output, Str) -> Try((Try(List(Str), [NoAction]), List(Str)), Str)
	commands_of = |result|
		match result {
			Ok({ actions: [action], run_spec: Some(spec), .. }) => Ok((Ok(action.argv), spec.entrypoint))
			Ok({ actions: [], run_spec: Some(spec), .. }) => Ok((Err(NoAction), spec.entrypoint))
			Ok(_) => Err("not a Bun target")
			Err(msg) => Err(msg)
		}
}

expect {
	out = Bun.run_target({ ..Rule.blank_input, src_artifact_ids: [7], srcs: ["s"] }, { steps: [Run(Cmd.new("bun").rest())], extra_env: ["CI"] })
	script = "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' \"\$@\""
	out
		== {
			depsets: [{ direct: [7], generated: [], transitive: [] }],
			actions: [],
			run_spec: Some({ entrypoint: ["/bin/sh", "-c", script, "--"], pass_through_env: Bun.pass_through_env.append("CI"), input_depset: 0, toolchains: ["bun"], exec: Any }),
			providers: [Target.default_info(0)],
			externals: [],
		}
}

expect {
	input = { ..Rule.blank_input, pkg: "libs/ts/result", name: "build", src_artifact_ids: [7] }
	steps = [MkdirParent(Out("dist/a")), Run(Cmd.new("bun").arg("build").args([Opt("--outfile", Out("dist/a"))]).rest())]
	out = Bun.cached_target(input, { steps, install: Bool.True, extra_outputs: ["dist/a.map"] })
	action_argv = Str.join_with(
		[
			"set -eu",
			"export TMPDIR=/tmp HOME=\"\$PWD/.sindri-home\"",
			"mkdir -p \"\$HOME\"",
			"for sindri_f in 'package.json' 'bun.lock' 'bunfig.toml'; do",
			"  [ -f \"\$sindri_f\" ] || { printf 'missing input %s: %s\\n' \"\$sindri_f\" 'add //:bun-workspace to this target'\\''s deps' >&2; exit 1; }",
			"done",
			"BUN_CACHE=\"\$PWD/.sindri-bun-cache\"",
			"mkdir -p \"\$BUN_CACHE\"",
			"link_packages() { [ -e \"\$1\" ] || return 0; ln -s \"\$@\" \"\$BUN_CACHE/\"; }",
			"link_packages \"\$(cd \"\$SINDRI_TOOLCHAIN_BUN_PACKAGES\" && pwd)\"/*",
			"bun install --frozen-lockfile --offline --cache-dir \"\$BUN_CACHE\"",
			"mkdir -p \"\$(dirname 'dist/a')\"",
			"exec 'bun' 'build' '--outfile' 'dist/a' \"\$@\"",
		],
		"\n",
	)
	replay_script = Str.join_with(
		[
			"set -eu",
			"SINDRI_OUTPUTS=\"\$PWD\"",
			"cd \"\$SINDRI_WORKSPACE_ROOT\"",
			"mkdir -p \"\$(dirname 'dist/a')\"",
			"rm -f 'dist/a'",
			"cp \"\$SINDRI_OUTPUTS\"/'dist/a' 'dist/a'",
			"mkdir -p \"\$(dirname 'dist/a.map')\"",
			"rm -f 'dist/a.map'",
			"cp \"\$SINDRI_OUTPUTS\"/'dist/a.map' 'dist/a.map'",
			"[ \"\$#\" -gt 0 ] || exit 0",
			"'bun' 'install' '--frozen-lockfile' >&2",
			"mkdir -p \"\$(dirname 'dist/a')\"",
			"exec 'bun' 'build' '--outfile' 'dist/a' \"\$@\"",
		],
		"\n",
	)
	match (out.actions, out.run_spec) {
		([action], Some(spec)) =>
			(action.argv == ["/bin/sh", "-c", action_argv, "--"])
				and (action.outputs == ["dist/a", "dist/a.map"])
				and (action.toolchains == ["bun", "bun_packages"])
				and (action.env == [{ key: "PATH", value: "/usr/bin:/bin" }])
				and (out.depsets == [{ direct: [7], generated: [], transitive: [] }, { direct: [], generated: ["dist/a", "dist/a.map"], transitive: [] }])
				and (spec.entrypoint == ["/bin/sh", "-c", replay_script, "--"])
				and (spec.input_depset == 1)
				and (spec.toolchains == ["bun"])
				and (out.providers == [Target.default_info(1)])
		_ => Bool.False
	}
}

expect {
	out = Bun.cached_target(Rule.blank_input, { steps: [Run(Cmd.new("bun").arg("lint").input(".").rest())], install: Bool.False, extra_outputs: [] })
	match (out.actions, out.run_spec) {
		([action], Some(spec)) =>
			(action.toolchains == ["bun"])
				and (action.outputs == [])
				and (Ok(action.argv) == Ok(Action.render(Bun.action_prelude(Bool.False).append(Run(Cmd.new("bun").arg("lint").input(".").rest())), Sandbox)))
				and (spec.entrypoint == ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n[ \"\$#\" -gt 0 ] || exit 0\n'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'lint' '.' \"\$@\"", "--"])
		_ => Bool.False
	}
}

expect
	Rule.run_spec_of(Ok(Bun.script_target(Rule.blank_input, "tools/rc.ts", ["--check"]))).map_ok(|s| (s.entrypoint, s.toolchains))
		== Ok((["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\nexec 'bun' 'tools/rc.ts' '--check' \"\$@\"", "--"], ["bun"]))

expect
	Action.render(Bun.type_check(["tsconfig.json", "tsconfig.test.json"]), Workspace)
		== [
			"/bin/sh",
			"-c",
			Str.join_with(
				[
					"set -eu",
					"cd \"\$SINDRI_WORKSPACE_ROOT\"",
					"'bun' 'check' '--build' '-p' 'tsconfig.json'",
					"'bun' 'check' '--build' '-p' 'tsconfig.test.json'",
					"sindri_status=0",
					"for sindri_each in \"\$@\"; do",
					"  'bun' 'check' '--build' '-p' \"\$sindri_each\" || { printf '%s failed for %s\\n' 'bun check --build -p' \"\$sindri_each\" >&2; sindri_status=1; }",
					"done",
					"[ \"\$sindri_status\" -eq 0 ] || exit \"\$sindri_status\"",
				],
				"\n",
			),
			"--",
		]

expect
	(Bun.hermetic(Rule.with_attrs(Rule.blank_input, [("hermetic", Bool(Bool.False))])) == Ok(Bool.False))
		and (Bun.hermetic(Rule.blank_input) == Ok(Bool.True))
		and (Bun.hermetic(Rule.with_attrs(Rule.blank_input, [("hermetic", String("no"))])) == Err("attribute 'hermetic' must be a boolean"))
