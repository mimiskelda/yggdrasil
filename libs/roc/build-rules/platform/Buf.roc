
import Action exposing [Step]
import Cmd
import Rule exposing [Input, Output]
import Attr
import Target

scripts_mount : Str
scripts_mount = "rule_scripts"

Buf :: [].{

	toolchains : List(Str)
	toolchains = ["buf"]

	pass_through_env : List(Str)
	pass_through_env = ["PATH", "HOME", "TMPDIR", "TERM", "NO_COLOR", "XDG_CACHE_HOME", "BUF_*"]

	require_workspace : Step
	require_workspace = RequireFiles(["buf.yaml"], "add //:buf-workspace to this target's deps")

	generator : Input -> Try(Cmd, Str)
	generator = |input| {
		vendor = Attr.string(input, "vendor")
		build_plugins = Attr.optional_string_list(input, "build_plugins")?
		(program, scope) =
			match Attr.string(input, "generator") {
				Ok(path) => (Cmd.new("bun").input(path), Attr.string(input, "scope").ok_or(""))
				Err(_) => (Cmd.new("bun").args([ToolchainPath(scripts_mount, "buf-generate.ts")]), Attr.required_string(input, "scope")?)
			}
		Ok(
			program
				.args(if (scope.is_empty()) [] else [Opt("--scope", Lit(scope))])
				.args(
					match vendor {
						Ok(dir) => [Opt("--vendor", In(Target.workspace_path(input, dir)))]
						Err(_) => []
					},
				)
				.args(build_plugins.map(|p| Opt("--build-plugin", Lit(p)))),
		)
	}

	generator_toolchains : Cmd -> List(Str)
	generator_toolchains = |cmd| Cmd.toolchains_of(cmd.args_of())

	cached_target : Input, List(Step) -> Output
	cached_target = |input, steps| {
		action =
			Action.new(0)
				.steps([Scratch(["HOME"]), Buf.require_workspace])
				.steps(steps)
				.toolchains(Buf.toolchains)
				.build()
		{
			depsets: [Target.inputs_depset(input), { direct: [], generated: action.outputs, transitive: [] }],
			actions: [action],
			run_spec: Some({
				entrypoint: Action.render([StopUnlessArgs].concat(steps), Workspace),
				pass_through_env: Buf.pass_through_env,
				input_depset: 1,
				toolchains: Buf.toolchains,
				exec: Any,
			}),
			providers: [Target.default_info(1)],
			externals: [],
		}
	}
}

expect {
	input = { ..Rule.blank_input, pkg: "proto", name: "lint", src_artifact_ids: [7] }
	out = Buf.cached_target(input, [Run(Cmd.new("buf").arg("lint").rest())])
	action_script = Str.join_with(
		[
			"set -eu",
			"export TMPDIR=/tmp HOME=\"\$PWD/.sindri-home\"",
			"mkdir -p \"\$HOME\"",
			"for sindri_f in 'buf.yaml'; do",
			"  [ -f \"\$sindri_f\" ] || { printf 'missing input %s: %s\\n' \"\$sindri_f\" 'add //:buf-workspace to this target'\\''s deps' >&2; exit 1; }",
			"done",
			"exec 'buf' 'lint' \"\$@\"",
		],
		"\n",
	)
	match (out.actions, out.run_spec) {
		([{ argv, toolchains: ["buf"], outputs: [], env, .. }], Some(spec)) =>
			(argv == ["/bin/sh", "-c", action_script, "--"])
				and (env == [{ key: "PATH", value: "/usr/bin:/bin" }])
				and (spec.entrypoint == ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n[ \"\$#\" -gt 0 ] || exit 0\nexec 'buf' 'lint' \"\$@\"", "--"])
				and (spec.toolchains == ["buf"])
				and (spec.input_depset == 1)
				and (out.depsets == [{ direct: [7], generated: [], transitive: [] }, { direct: [], generated: [], transitive: [] }])
		_ => Bool.False
	}
}

expect {
	render = |attrs| Buf.generator(Rule.with_attrs({ ..Rule.blank_input, pkg: "proto" }, attrs)).map_ok(Cmd.render)
	(render([("scope", String("acme"))]) == Ok(["bun", "\$SINDRI_TOOLCHAIN_RULE_SCRIPTS/buf-generate.ts", "--scope", "acme"]))
		and (render([("scope", String("acme")), ("vendor", String("vendor")), ("build_plugins", Array([String("@acme/a"), String("@acme/b")]))])
			== Ok(["bun", "\$SINDRI_TOOLCHAIN_RULE_SCRIPTS/buf-generate.ts", "--scope", "acme", "--vendor", "proto/vendor", "--build-plugin", "@acme/a", "--build-plugin", "@acme/b"]))
		and (render([]) == Err("missing required string attribute 'scope'"))
		and (render([("generator", String("tools/gen.ts"))]) == Ok(["bun", "tools/gen.ts"]))
		and (Buf.generator(Rule.with_attrs(Rule.blank_input, [("scope", String("acme"))])).map_ok(Buf.generator_toolchains) == Ok(["rule_scripts"]))
		and (Buf.generator(Rule.with_attrs(Rule.blank_input, [("generator", String("g.ts"))])).map_ok(Buf.generator_toolchains) == Ok([]))
}
