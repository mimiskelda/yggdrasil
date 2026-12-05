import Cmd exposing [Arg]
import Rule

Action :: {
	input_depset : U64,
	step_list : List(Step),
	toolchain_list : List(Str),
	env_vars : List(Rule.EnvVar),
	extra : List(Str),
	exec : Rule.Exec,
}.{

	Step := [
		Run(Cmd),
		RunEach(Cmd, List(Arg)),
		RunTo(Cmd, Arg),
		RunToStderr(Cmd),
		Scratch(List(Str)),
		TempDir(Str),
		RequireFiles(List(Str), Str),
		BunOfflineInstall,
		AbsolutePath,
		Untar(Arg, Str),
		Tar(Str, Arg),
		MkdirParent(Arg),
		Copy(Arg, Arg),
		OnlyFile(Str, Str, Arg),
		CopyToWorkspace(List(Str)),
		StopUnlessArgs,
		Script(List(Str), List((Str, Arg))),
	]

	new : U64 -> Action
	new = |input_depset| { input_depset, step_list: [], toolchain_list: [], env_vars: [{ key: "PATH", value: "/usr/bin:/bin" }], extra: [], exec: Any }

	on_target : Action -> Action
	on_target = |action| { ..action, exec: Target }

	step : Action, Step -> Action
	step = |action, s| action.steps([s])

	steps : Action, List(Step) -> Action
	steps = |action, list| { ..action, step_list: action.step_list.concat(list) }

	run : Action, Cmd -> Action
	run = |action, cmd| action.steps([Run(cmd)])

	toolchains : Action, List(Str) -> Action
	toolchains = |action, names| { ..action, toolchain_list: action.toolchain_list.concat(names) }

	env : Action, Str, Str -> Action
	env = |action, key, value| { ..action, env_vars: action.env_vars.drop_if(|e| e.key == key).append({ key, value }) }

	extra_outputs : Action, List(Str) -> Action
	extra_outputs = |action, paths| { ..action, extra: action.extra.concat(paths) }

	build : Action -> Rule.Action
	build = |action| {
		argv: Action.render(action.step_list, Sandbox),
		env: action.env_vars,
		input_depset: action.input_depset,
		outputs: dedup(Action.outputs(action.step_list).concat(action.extra)),
		platform_properties: [],
		toolchains: action.toolchain_list,
		exec: action.exec,
	}

	outputs : List(Step) -> List(Str)
	outputs = |list| dedup(Cmd.outputs_of(list.join_map(step_args)))

	render : List(Step), [Sandbox, Workspace] -> List(Str)
	render = |list, place| {
		direct =
			match list {
				[Run(cmd)] => cmd.direct(place)
				_ => Err(NeedsShell)
			}
		match direct {
			Ok(argv) => argv
			Err(NeedsShell) => ["/bin/sh", "-c", script(list, place), "--"]
		}
	}
}

script : List(Step), [Sandbox, Workspace] -> Str
script = |list, place| {
	root = if (place == Sandbox) "\$PWD" else "\$SINDRI_WORKSPACE_ROOT"
	copies = list.any(is_copy_to_workspace)
	enter =
		match place {
			Sandbox => []
			Workspace => (if (copies) ["SINDRI_OUTPUTS=\"\$PWD\""] else []).append("cd \"\$SINDRI_WORKSPACE_ROOT\"")
		}
	absolute_toolchains = dedup(Cmd.toolchains_of(list.join_map(step_args))).map(absolute_toolchain)
	(init, last) =
		match list.last() {
			Ok(Run(cmd)) if !list.any(keeps_shell) => (list.drop_last(1), [cmd.exec_line()])
			_ => (list, [])
		}
	(body, _) =
		init.fold(
			([], []),
			|(lines, temps), s| {
				(more, after) = step_lines(s, place, root, temps)
				(lines.concat(more), after)
			},
		)
	Str.join_with(["set -eu"].concat(enter).concat(absolute_toolchains).concat(body).concat(last), "\n")
}

absolute_toolchain : Str -> Str
absolute_toolchain = |name| {
	env_var = "SINDRI_TOOLCHAIN_${name.with_ascii_uppercased()}"
	"case \"\$${env_var}\" in /*) ;; *) ${env_var}=\"\$PWD/\$${env_var}\" ;; esac"
}

step_lines : Step, [Sandbox, Workspace], Str, List(Str) -> (List(Str), List(Str))
step_lines = |s, place, root, temps|
	match s {
		TempDir(v) => {
			all = temps.append(v)
			removals = Str.join_with(all.map(|t| "\"\$${t}\""), " ")
			(["${v}=\"\$(mktemp -d \"\${TMPDIR:-/tmp}/sindri.XXXXXX\")\"", "trap 'rm -rf ${removals}' EXIT"], all)
		}
		_ => (lines_of(s, place, root), temps)
	}

lines_of : Step, [Sandbox, Workspace], Str -> List(Str)
lines_of = |s, place, root|
	match s {
		Run(cmd) => [cmd.shell_line()]
		RunEach(cmd, items) => {
			each = cmd.args([Env("sindri_each")])
			[
				"sindri_status=0",
				"for sindri_each in ${cmd.shell_words(items)}; do",
				"  ${each.shell_line()} || { printf '%s failed for %s\\n' ${Cmd.shell_quote(Str.join_with(cmd.render(), " "))} \"\$sindri_each\" >&2; sindri_status=1; }",
				"done",
				"[ \"\$sindri_status\" -eq 0 ] || exit \"\$sindri_status\"",
			]
		}
		RunTo(cmd, dest) => ["${cmd.shell_line()} >${Cmd.shell_word(dest)}"]
		RunToStderr(cmd) => ["${cmd.shell_line()} >&2"]
		Scratch(vars) => {
			exports = vars.map(|v| "${v}=\"${root}/${scratch_dir(v)}\"")
			[
				Str.join_with(["export TMPDIR=/tmp"].concat(exports), " "),
				Str.join_with(["mkdir -p"].concat(vars.map(|v| "\"\$${v}\"")), " "),
			]
		}
		TempDir(_) => []
		RequireFiles(files, hint) => [
			"for sindri_f in ${Str.join_with(files.map(Cmd.shell_quote), " ")}; do",
			"  [ -f \"\$sindri_f\" ] || { printf 'missing input %s: %s\\n' \"\$sindri_f\" ${Cmd.shell_quote(hint)} >&2; exit 1; }",
			"done",
		]
		BunOfflineInstall => [
			"BUN_CACHE=\"${root}/.sindri-bun-cache\"",
			"mkdir -p \"\$BUN_CACHE\"",
			"link_packages() { [ -e \"\$1\" ] || return 0; ln -s \"\$@\" \"\$BUN_CACHE/\"; }",
			"link_packages \"\$(cd \"\$SINDRI_TOOLCHAIN_BUN_PACKAGES\" && pwd)\"/*",
			"bun install --frozen-lockfile --offline --cache-dir \"\$BUN_CACHE\"",
		]
		AbsolutePath => [
			"set -f",
			"sindri_path=",
			"IFS=:",
			"for sindri_d in \$PATH; do case \"\$sindri_d\" in /*) ;; *) sindri_d=\"${root}/\$sindri_d\" ;; esac; sindri_path=\"\${sindri_path:+\$sindri_path:}\$sindri_d\"; done",
			"unset IFS",
			"set +f",
			"export PATH=\"\$sindri_path\"",
		]
		Untar(archive, dir) => ["mkdir -p \"${dir}\"", "tar -xf ${Cmd.shell_word(archive)} -C \"${dir}\""]
		Tar(dir, archive) => {
			dest = Cmd.shell_word(archive)
			["mkdir -p \"\$(dirname ${dest})\"", "tar -c${compression(archive)}f ${dest} -C \"${dir}\" ."]
		}
		MkdirParent(path) => ["mkdir -p \"\$(dirname ${Cmd.shell_word(path)})\""]
		Copy(src, dest) => ["cp ${Cmd.shell_word(src)} ${Cmd.shell_word(dest)}"]
		OnlyFile(dir, suffix, dest) => {
			what = "${Cmd.shell_quote(suffix)} \"${dir}\""
			[
				"sindri_only=",
				"for sindri_f in \"${dir}\"/*${Cmd.shell_quote(suffix)}; do",
				"  [ -f \"\$sindri_f\" ] || continue",
				"  [ -z \"\$sindri_only\" ] || { printf 'more than one %s file in %s\\n' ${what} >&2; exit 1; }",
				"  sindri_only=\"\$sindri_f\"",
				"done",
				"[ -n \"\$sindri_only\" ] || { printf 'no %s file in %s\\n' ${what} >&2; exit 1; }",
				"cp \"\$sindri_only\" ${Cmd.shell_word(dest)}",
			]
		}
		CopyToWorkspace(paths) =>
			match place {
				Sandbox => []
				Workspace =>
					paths.join_map(
						|p| {
							q = Cmd.shell_quote(p)
							["mkdir -p \"\$(dirname ${q})\"", "rm -f ${q}", "cp \"\$SINDRI_OUTPUTS\"/${q} ${q}"]
						},
					)
			}
		StopUnlessArgs =>
			match place {
				Sandbox => []
				Workspace => ["[ \"\$#\" -gt 0 ] || exit 0"]
			}
		Script(lines, vars) => vars.map(|(name, value)| "${name}=${Cmd.shell_word(value)}").concat(lines)
	}

step_args : Step -> List(Arg)
step_args = |s|
	match s {
		Run(cmd) => cmd_args(cmd)
		RunEach(cmd, items) => cmd_args(cmd).concat(items)
		RunTo(cmd, dest) => cmd_args(cmd).append(dest)
		RunToStderr(cmd) => cmd_args(cmd)
		Untar(archive, _) | Tar(_, archive) | MkdirParent(archive) => [archive]
		Copy(src, dest) => [src, dest]
		OnlyFile(_, _, dest) => [dest]
		Script(_, vars) => vars.map(|(_, value)| value)
		_ => []
	}

cmd_args : Cmd -> List(Arg)
cmd_args = |cmd| cmd.args_of()

keeps_shell : Step -> Bool
keeps_shell = |s|
	match s {
		TempDir(_) | Script(_, _) => Bool.True
		_ => Bool.False
	}

is_copy_to_workspace : Step -> Bool
is_copy_to_workspace = |s|
	match s {
		CopyToWorkspace(_) => Bool.True
		_ => Bool.False
	}

scratch_dir : Str -> Str
scratch_dir = |v|
	match v {
		"HOME" => ".sindri-home"
		"CARGO_HOME" => ".sindri-cargo-home"
		"CARGO_TARGET_DIR" => ".sindri-cargo-target"
		"ZIG_GLOBAL_CACHE_DIR" => ".sindri-zig-cache"
		_ => ".sindri-${v.with_ascii_lowercased().replace_each("_", "-")}"
	}

compression : Arg -> Str
compression = |archive| {
	name =
		match archive {
			In(p) | Out(p) | Lit(p) => p
			_ => ""
		}
	if name.ends_with(".tar.xz") or name.ends_with(".txz") {
		"J"
	} else if name.ends_with(".tar.gz") or name.ends_with(".tgz") {
		"z"
	} else {
		""
	}
}

dedup : List(Str) -> List(Str)
dedup = |list| list.fold([], |acc, x| if (acc.contains(x)) acc else acc.append(x))

zig : Cmd
zig = Cmd.new("zig").arg("build").in_dir("apps/sindri")

expect
	(Action.render([Run(Cmd.new("bun").arg("test").input("./scripts").rest())], Sandbox) == ["bun", "test", "./scripts"])
		and (Action.render([Run(Cmd.new("bun").arg("test").rest())], Workspace) == ["bun", "test"])

expect {
	compile = Cmd.new("bun").arg("build").input("src/main.ts").args([OptEq("--outfile", Out("dist/my app")), Lit("--define=X='\$y'")])
	(Action.render([MkdirParent(Out("dist/my app")), Run(compile)], Sandbox)
		== ["/bin/sh", "-c", "set -eu\nmkdir -p \"\$(dirname 'dist/my app')\"\nexec 'bun' 'build' 'src/main.ts' '--outfile=dist/my app' '--define=X='\\''\$y'\\'''", "--"])
		and (Action.render([Run(Cmd.new("bun").arg("test").in_dir("pkg"))], Sandbox) == ["/bin/sh", "-c", "set -eu\ncd 'pkg' && exec 'bun' 'test'", "--"])
		and (Action.render([Run(Cmd.new("bun").arg("test").input("a"))], Workspace) == ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\nexec 'bun' 'test' 'a'", "--"])
}

expect {
	replay = [StopUnlessArgs, Run(zig.arg("test").rest())]
	(Action.render(replay, Sandbox) == ["/bin/sh", "-c", "set -eu\ncd 'apps/sindri' && exec 'zig' 'build' 'test' \"\$@\"", "--"])
		and (Action.render(replay, Workspace) == ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n[ \"\$#\" -gt 0 ] || exit 0\ncd 'apps/sindri' && exec 'zig' 'build' 'test' \"\$@\"", "--"])
}

expect {
	build = zig.args([Lit("test"), OptEq("-Dwasmtime-prefix", Toolchain("wasmtime")), OptEq("-Drust-ffi", In("dist/libffi.a"))])
	steps = [Scratch(["HOME", "ZIG_GLOBAL_CACHE_DIR"]), AbsolutePath, Untar(In("libs/zig/curl/zig-cache.tar.xz"), "\$ZIG_GLOBAL_CACHE_DIR"), Run(zig.flag("--fetch")), Run(build), Tar("\$ZIG_GLOBAL_CACHE_DIR", Out("apps/sindri/cache.tar.xz"))]
	expected = Str.join_with(
		[
			"set -eu",
			"case \"\$SINDRI_TOOLCHAIN_WASMTIME\" in /*) ;; *) SINDRI_TOOLCHAIN_WASMTIME=\"\$PWD/\$SINDRI_TOOLCHAIN_WASMTIME\" ;; esac",
			"export TMPDIR=/tmp HOME=\"\$PWD/.sindri-home\" ZIG_GLOBAL_CACHE_DIR=\"\$PWD/.sindri-zig-cache\"",
			"mkdir -p \"\$HOME\" \"\$ZIG_GLOBAL_CACHE_DIR\"",
			"set -f",
			"sindri_path=",
			"IFS=:",
			"for sindri_d in \$PATH; do case \"\$sindri_d\" in /*) ;; *) sindri_d=\"\$PWD/\$sindri_d\" ;; esac; sindri_path=\"\${sindri_path:+\$sindri_path:}\$sindri_d\"; done",
			"unset IFS",
			"set +f",
			"export PATH=\"\$sindri_path\"",
			"mkdir -p \"\$ZIG_GLOBAL_CACHE_DIR\"",
			"tar -xf 'libs/zig/curl/zig-cache.tar.xz' -C \"\$ZIG_GLOBAL_CACHE_DIR\"",
			"(cd 'apps/sindri' && 'zig' 'build' '--fetch')",
			"(cd 'apps/sindri' && 'zig' 'build' 'test' '-Dwasmtime-prefix='\"\$SINDRI_TOOLCHAIN_WASMTIME\" '-Drust-ffi=../../dist/libffi.a')",
			"mkdir -p \"\$(dirname 'apps/sindri/cache.tar.xz')\"",
			"tar -cJf 'apps/sindri/cache.tar.xz' -C \"\$ZIG_GLOBAL_CACHE_DIR\" .",
		],
		"\n",
	)
	Action.render(steps, Sandbox) == ["/bin/sh", "-c", expected, "--"]
}

expect {
	out = "dist/app"
	action =
		Action.new(2)
			.steps([MkdirParent(Out(out)), RunTo(Cmd.new("cat").input("a"), Out("dist/cat.txt")), Copy(In("a"), Out("dist/copy"))])
			.run(Cmd.new("bun").arg("build").args([OptEq("--outfile", Out(out))]))
			.toolchains(["bun"])
			.env("PATH", "/opt/bin")
			.env("CI", "1")
			.extra_outputs(["dist/app.map"])
			.build()
	(action.outputs == ["dist/app", "dist/cat.txt", "dist/copy", "dist/app.map"])
		and (action.input_depset == 2)
		and (action.toolchains == ["bun"])
		and (action.env == [{ key: "PATH", value: "/opt/bin" }, { key: "CI", value: "1" }])
		and (action.platform_properties == [])
		and (action.exec == Any)
		and (action.argv.first() == Ok("/bin/sh"))
		and (Action.new(0).run(Cmd.new("bun").arg("x").output("dist/y")).build().argv == ["bun", "x", "dist/y"])
}

expect
	Action.render([CopyToWorkspace(["dist/my app"]), StopUnlessArgs], Workspace)
		== ["/bin/sh", "-c", "set -eu\nSINDRI_OUTPUTS=\"\$PWD\"\ncd \"\$SINDRI_WORKSPACE_ROOT\"\nmkdir -p \"\$(dirname 'dist/my app')\"\nrm -f 'dist/my app'\ncp \"\$SINDRI_OUTPUTS\"/'dist/my app' 'dist/my app'\n[ \"\$#\" -gt 0 ] || exit 0", "--"]

expect
	Action.render([RunToStderr(Cmd.new("bun").arg("install").flag("--frozen-lockfile")), RunToStderr(Cmd.new("bun").arg("x").in_dir("pkg")), Run(Cmd.new("bun").rest())], Workspace)
		== ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\n(cd 'pkg' && 'bun' 'x') >&2\nexec 'bun' \"\$@\"", "--"]

expect
	Action.render([TempDir("A"), Run(Cmd.new("ls"))], Sandbox)
		== ["/bin/sh", "-c", "set -eu\nA=\"\$(mktemp -d \"\${TMPDIR:-/tmp}/sindri.XXXXXX\")\"\ntrap 'rm -rf \"\$A\"' EXIT\n'ls'", "--"]

expect
	Action.render([Script(["f() { echo ok; }"], []), Run(Cmd.new("f"))], Sandbox)
		== ["/bin/sh", "-c", "set -eu\nf() { echo ok; }\n'f'", "--"]

expect
	Action.render([TempDir("A"), TempDir("B")], Sandbox)
		== ["/bin/sh", "-c", "set -eu\nA=\"\$(mktemp -d \"\${TMPDIR:-/tmp}/sindri.XXXXXX\")\"\ntrap 'rm -rf \"\$A\"' EXIT\nB=\"\$(mktemp -d \"\${TMPDIR:-/tmp}/sindri.XXXXXX\")\"\ntrap 'rm -rf \"\$A\" \"\$B\"' EXIT", "--"]

expect
	Action.render([RunEach(Cmd.new("roc").arg("check").in_dir("libs/roc"), [In("libs/roc/a.roc"), Rest])], Workspace)
		== [
			"/bin/sh",
			"-c",
			Str.join_with(
				[
					"set -eu",
					"cd \"\$SINDRI_WORKSPACE_ROOT\"",
					"sindri_status=0",
					"for sindri_each in 'a.roc' \"\$@\"; do",
					"  (cd 'libs/roc' && 'roc' 'check' \"\$sindri_each\") || { printf '%s failed for %s\\n' 'roc check' \"\$sindri_each\" >&2; sindri_status=1; }",
					"done",
					"[ \"\$sindri_status\" -eq 0 ] || exit \"\$sindri_status\"",
				],
				"\n",
			),
			"--",
		]

expect {
	steps = [
		RequireFiles(["package.json", "bun.lock"], "add //:bun-workspace to this target's deps"),
		OnlyFile("\$CARGO_TARGET_DIR/release", ".a", Out("dist/lib.a")),
		Script(["echo \"\$NAME\" \"\$OUT\""], [("NAME", Lit("it's")), ("OUT", Out("dist/x"))]),
		BunOfflineInstall,
	]
	expected = Str.join_with(
		[
			"set -eu",
			"for sindri_f in 'package.json' 'bun.lock'; do",
			"  [ -f \"\$sindri_f\" ] || { printf 'missing input %s: %s\\n' \"\$sindri_f\" 'add //:bun-workspace to this target'\\''s deps' >&2; exit 1; }",
			"done",
			"sindri_only=",
			"for sindri_f in \"\$CARGO_TARGET_DIR/release\"/*'.a'; do",
			"  [ -f \"\$sindri_f\" ] || continue",
			"  [ -z \"\$sindri_only\" ] || { printf 'more than one %s file in %s\\n' '.a' \"\$CARGO_TARGET_DIR/release\" >&2; exit 1; }",
			"  sindri_only=\"\$sindri_f\"",
			"done",
			"[ -n \"\$sindri_only\" ] || { printf 'no %s file in %s\\n' '.a' \"\$CARGO_TARGET_DIR/release\" >&2; exit 1; }",
			"cp \"\$sindri_only\" 'dist/lib.a'",
			"NAME='it'\\''s'",
			"OUT='dist/x'",
			"echo \"\$NAME\" \"\$OUT\"",
			"BUN_CACHE=\"\$PWD/.sindri-bun-cache\"",
			"mkdir -p \"\$BUN_CACHE\"",
			"link_packages() { [ -e \"\$1\" ] || return 0; ln -s \"\$@\" \"\$BUN_CACHE/\"; }",
			"link_packages \"\$(cd \"\$SINDRI_TOOLCHAIN_BUN_PACKAGES\" && pwd)\"/*",
			"bun install --frozen-lockfile --offline --cache-dir \"\$BUN_CACHE\"",
		],
		"\n",
	)
	(Action.render(steps, Sandbox) == ["/bin/sh", "-c", expected, "--"])
		and (Action.outputs(steps) == ["dist/lib.a", "dist/x"])
}
