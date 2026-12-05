app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action
import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Bun
import pf.Target

declared_providers = ["DefaultInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	entries = Attr.string_list(input, "entry_points")?
	if entries.is_empty() {
		Err("attribute 'entry_points' must not be empty")
	} else {
		flags = Attr.optional_string_list(input, "flags")?
		target = Attr.string_or(input, "target", "bun")
		outdir = outdir_of(input)
		build =
			Cmd.new("bun")
				.arg("build")
				.opt_eq("--target", target)
				.opt_eq("--outdir", outdir)
				.args(flags.map(|f| Lit(f)))
				.args(entries.map(|e| In(Target.workspace_path(input, e))))
				.rest()
		hermetic = Bun.hermetic(input)?
		outs =
			if hermetic {
				match Attr.get(input, "outs") {
					Ok(_) => Attr.string_list(input, "outs")?
					Err(Absent) => entries.map(js_name)
				}
			} else {
				[]
			}
		Ok(Bun.cached_or_run(input, hermetic, { steps: [Run(build)], install: Bool.True, extra_outputs: outs.map(|o| "${outdir}/${o}"), extra_env: [] }))
	}
}

outdir_of : Input -> Str
outdir_of = |input| Attr.string_or(input, "outdir", if (input.pkg.is_empty()) "dist" else "dist/${input.pkg}")

js_name : Str -> Str
js_name = |entry| {
	base = entry.split_on("/").last().ok_or(entry)
	match base.split_last(".") {
		Ok({ before, after: _ }) if !before.is_empty() => "${before}.js"
		_ => "${base}.js"
	}
}

build = |attrs| Rule.with_attrs({ ..Rule.blank_input, pkg: "libs/ts/result", name: "build" }, attrs)

expect {
	attrs = [("entry_points", Array([String("a.ts"), String("b.ts")])), ("target", String("node")), ("outdir", String("out")), ("flags", String("--minify"))]
	build_line = "'bun' 'build' '--target=node' '--outdir=out' '--minify' 'libs/ts/result/a.ts' 'libs/ts/result/b.ts' \"\$@\""
	copy = |o| ["mkdir -p \"\$(dirname '${o}')\"", "rm -f '${o}'", "cp \"\$SINDRI_OUTPUTS\"/'${o}' '${o}'"]
	cached = Str.join_with(
		["set -eu", "SINDRI_OUTPUTS=\"\$PWD\"", "cd \"\$SINDRI_WORKSPACE_ROOT\""]
			.concat(copy("out/a.js"))
			.concat(copy("out/b.js"))
			.concat(["[ \"\$#\" -gt 0 ] || exit 0", "'bun' 'install' '--frozen-lockfile' >&2", "exec ${build_line}"]),
		"\n",
	)
	workspace = "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\nexec ${build_line}"
	[build(attrs), build(attrs.append(("hermetic", Bool(Bool.False)))), build([]), build([("entry_points", Array([]))])].map(|input| Bun.commands_of(rule(input)).map_ok(|(_, run)| run))
		== [
			Ok(["/bin/sh", "-c", cached, "--"]),
			Ok(["/bin/sh", "-c", workspace, "--"]),
			Err("missing required attribute 'entry_points'"),
			Err("attribute 'entry_points' must not be empty"),
		]
}

expect
	[
		build([("entry_points", Array([String("index.ts"), String("src/cli.tsx"), String(".hidden"), String("noext")]))]),
		build([("entry_points", String("index.ts")), ("outdir", String("out")), ("outs", Array([String("index.js"), String("chunk.js")]))]),
	].map(
		|input|
			match rule(input) {
				Ok({ actions: [action], .. }) => Ok(action.outputs)
				_ => Err("expected one action")
			},
	)
		== [
			Ok(["dist/libs/ts/result/index.js", "dist/libs/ts/result/cli.js", "dist/libs/ts/result/.hidden.js", "dist/libs/ts/result/noext.js"]),
			Ok(["out/index.js", "out/chunk.js"]),
		]

expect
	[build([("entry_points", String("index.ts"))]), { ..build([("entry_points", String("index.ts"))]), pkg: "" }].map(|input| Bun.commands_of(rule(input)).map_ok(|(action, _)| action))
		== [
			Ok(Ok(Action.render(Bun.action_prelude(Bool.True).append(Run(Cmd.new("bun").arg("build").opt_eq("--target", "bun").opt_eq("--outdir", "dist/libs/ts/result").input("libs/ts/result/index.ts").rest())), Sandbox))),
			Ok(Ok(Action.render(Bun.action_prelude(Bool.True).append(Run(Cmd.new("bun").arg("build").opt_eq("--target", "bun").opt_eq("--outdir", "dist").input("index.ts").rest())), Sandbox))),
		]
