app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action exposing [Step]
import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Bun
import pf.Exec
import pf.Target

declared_providers = ["DefaultInfo", "ExecutableInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	output_path = Attr.required_string(input, "output_path")?
	steps = compile_steps(input)?
	hermetic = Bun.hermetic(input)?
	native = native_flags(Attr.optional_string_list(input, "flags")?)
	out = Bun.cached_or_run(input, hermetic, { steps, install: Bool.True, extra_outputs: [], extra_env: [] })
	Ok(Exec.add_provider(Target.on_target_if(out, native), { path: output_path }))
}

native_flags : List(Str) -> Bool
native_flags = |flags| {
	(named, _) =
		flags.fold(
			([], Bool.False),
			|(found, value_next), f|
				if value_next {
					(found.append(f), Bool.False)
				} else if f == "--target" {
					(found, Bool.True)
				} else if f.starts_with("--target=") {
					(found.append(f.drop_prefix("--target=")), Bool.False)
				} else {
					(found, Bool.False)
				},
		)
	named.all(|t| t.contains("darwin"))
}

compile_steps : Input -> Try(List(Step), Str)
compile_steps = |input| {
	entry = Attr.required_string(input, "entry_point")?
	output_path = Attr.required_string(input, "output_path")?
	aot = Attr.bool_or(input, "aot", Bool.True)?
	flags = Attr.optional_string_list(input, "flags")?
	build_deps =
		match Attr.string(input, "package_name") {
			Ok(pkg) if !pkg.is_empty() => [Run(Cmd.new("bun").arg("run").opt("--filter", "${pkg}...").arg("build"))]
			_ => []
		}
	compile =
		Cmd.new("bun")
			.arg("build")
			.input(Target.workspace_path(input, entry))
			.args([Opt("--outfile", Out(output_path)), Lit("--compile")])
			.args(if (aot) [Lit("--aot")] else [])
			.args(flags.map(|f| Lit(f)))
			.rest()
	Ok(build_deps.concat([MkdirParent(Out(output_path)), Run(compile)]))
}

native = |attrs| Rule.with_attrs({ ..Rule.blank_input, pkg: "apps/regent", name: "native" }, attrs)

required = [("entry_point", String("native/cli.ts")), ("output_path", String("dist/regent"))]

expect
	[
		native(required),
		native(required.concat([("aot", Bool(Bool.False)), ("flags", Array([String("--minify")])), ("package_name", String("@mimiskelda/regent-cli"))])),
		native(required.drop_first(1)),
		native(required.drop_last(1)),
		native(required.append(("aot", String("no")))),
	].map(|input| compile_steps(input).map_ok(|steps| Action.render(steps, Workspace)))
		== [
			Ok(["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\nmkdir -p \"\$(dirname 'dist/regent')\"\nexec 'bun' 'build' 'apps/regent/native/cli.ts' '--outfile' 'dist/regent' '--compile' '--aot' \"\$@\"", "--"]),
			Ok(["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'run' '--filter' '@mimiskelda/regent-cli...' 'build'\nmkdir -p \"\$(dirname 'dist/regent')\"\nexec 'bun' 'build' 'apps/regent/native/cli.ts' '--outfile' 'dist/regent' '--compile' '--minify' \"\$@\"", "--"]),
			Err("missing required string attribute 'entry_point'"),
			Err("missing required string attribute 'output_path'"),
			Err("attribute 'aot' must be a boolean"),
		]

expect
	match (rule(native(required)), rule(native(required.append(("hermetic", Bool(Bool.False)))))) {
		(Ok({ actions: [action], providers: cached, .. }), Ok({ actions: [], providers: run, run_spec: Some(spec), .. })) =>
			(action.outputs == ["dist/regent"])
				and (Ok(action.argv) == compile_steps(native(required)).map_ok(|steps| Action.render(Bun.action_prelude(Bool.True).concat(steps), Sandbox)))
				and (Ok(spec.entrypoint) == compile_steps(native(required)).map_ok(|steps| Action.render([Bun.workspace_install].concat(steps), Workspace)))
				and cached.contains(Exec.provider({ path: "dist/regent" }))
				and run.contains(Exec.provider({ path: "dist/regent" }))
		_ => Bool.False
	}

expect {
	with_flags = |flags| native(required.append(("flags", Array(flags.map(|f| String(f))))))
	[
		native(required),
		with_flags(["--minify", "--target=bun-darwin-arm64"]),
		with_flags(["--target", "bun-darwin-x64"]),
		with_flags(["--target=bun-linux-x64"]),
		with_flags(["--target", "bun-linux-arm64", "--minify"]),
		native(required.append(("hermetic", Bool(Bool.False)))),
	].map(|input| Rule.execs_of(rule(input)))
		== [Ok([Target, Target]), Ok([Target, Target]), Ok([Target, Target]), Ok([Any, Any]), Ok([Any, Any]), Ok([Target])]
}
