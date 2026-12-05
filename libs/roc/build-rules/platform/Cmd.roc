Cmd :: { program : Str, arguments : List(Arg), dir : Str }.{

	Arg := [Lit(Str), In(Str), Out(Str), Env(Str), Toolchain(Str), ToolchainPath(Str, Str), Rest, Opt(Str, Arg), OptEq(Str, Arg)].{
		is_eq : _
	}

	new : Str -> Cmd
	new = |program| { program, arguments: [], dir: "" }

	arg : Cmd, Str -> Cmd
	arg = |cmd, s| cmd.args([Lit(s)])

	flag : Cmd, Str -> Cmd
	flag = |cmd, f| cmd.args([Lit(f)])

	opt : Cmd, Str, Str -> Cmd
	opt = |cmd, name, s| cmd.args([Opt(name, Lit(s))])

	opt_eq : Cmd, Str, Str -> Cmd
	opt_eq = |cmd, name, s| cmd.args([OptEq(name, Lit(s))])

	input : Cmd, Str -> Cmd
	input = |cmd, path| cmd.args([In(path)])

	output : Cmd, Str -> Cmd
	output = |cmd, path| cmd.args([Out(path)])

	args : Cmd, List(Arg) -> Cmd
	args = |cmd, list| { ..cmd, arguments: cmd.arguments.concat(list) }

	rest : Cmd -> Cmd
	rest = |cmd| cmd.args([Rest])

	in_dir : Cmd, Str -> Cmd
	in_dir = |cmd, dir| { ..cmd, dir }

	render : Cmd -> List(Str)
	render = |cmd| [cmd.program].concat(words(cmd).map(plain_word))

	args_of : Cmd -> List(Arg)
	args_of = |cmd| cmd.arguments

	outputs_of : List(Arg) -> List(Str)
	outputs_of = |arguments| arguments.join_map(arg_outputs)

	outputs : Cmd -> List(Str)
	outputs = |cmd| Cmd.outputs_of(cmd.arguments)

	toolchains_of : List(Arg) -> List(Str)
	toolchains_of = |arguments| arguments.join_map(arg_toolchains)

	shell_word : Arg -> Str
	shell_word = |a| Str.join_with(arg_words(a, []).map(quoted_word), " ")

	shell_words : Cmd, List(Arg) -> Str
	shell_words = |cmd, list| Str.join_with(list.join_map(|a| arg_words(a, path_components(cmd.dir))).map(quoted_word), " ")

	shell_line : Cmd -> Str
	shell_line = |cmd| {
		line = command_text(cmd)
		if (cmd.dir.is_empty()) line else "(cd ${Cmd.shell_quote(cmd.dir)} && ${line})"
	}

	exec_line : Cmd -> Str
	exec_line = |cmd| {
		line = "exec ${command_text(cmd)}"
		if (cmd.dir.is_empty()) line else "cd ${Cmd.shell_quote(cmd.dir)} && ${line}"
	}

	direct : Cmd, [Sandbox, Workspace] -> Try(List(Str), [NeedsShell])
	direct = |cmd, place| {
		head = cmd.arguments.drop_last(1)
		plain = |list| list.all(|a| !uses_var(a) and (place == Sandbox or !uses_path(a)))
		if !cmd.dir.is_empty() {
			Err(NeedsShell)
		} else {
			match place {
				Sandbox => {
					kept = cmd.arguments.drop_if(|a| a == Rest)
					if (plain(kept)) Ok(Cmd.render({ ..cmd, arguments: kept })) else Err(NeedsShell)
				}
				Workspace =>
					if (cmd.arguments.last() == Ok(Rest) and plain(head)) Ok(Cmd.render({ ..cmd, arguments: head })) else Err(NeedsShell)
			}
		}
	}

	shell_quote : Str -> Str
	shell_quote = |s| "'${s.replace_each("'", "'\\''")}'"
}

Part : [Text(Str), Var(Str)]

command_text : Cmd -> Str
command_text = |cmd| Str.join_with([Cmd.shell_quote(cmd.program)].concat(words(cmd).map(quoted_word)), " ")

words : Cmd -> List(List(Part))
words = |cmd| cmd.arguments.join_map(|a| arg_words(a, path_components(cmd.dir)))

arg_words : Arg, List(Str) -> List(List(Part))
arg_words = |a, dir|
	match a {
		Lit(s) => [[Text(s)]]
		In(path) => [[Text(relative(dir, path))]]
		Out(path) => [[Text(relative(dir, path))]]
		Env(name) => [[Var(name)]]
		Toolchain(name) => [[Var(toolchain_var(name))]]
		ToolchainPath(name, path) => [[Var(toolchain_var(name)), Text("/${path}")]]
		Rest => [[Var("@")]]
		Opt(name, value) => [[Text(name)]].concat(arg_words(value, dir))
		OptEq(name, value) =>
			match arg_words(value, dir) {
				[first, .. as others] => [[Text("${name}=")].concat(first)].concat(others)
				[] => [[Text("${name}=")]]
			}
	}

arg_outputs : Arg -> List(Str)
arg_outputs = |a|
	match a {
		Out(path) => [path]
		Opt(_, value) | OptEq(_, value) => arg_outputs(value)
		_ => []
	}

arg_toolchains : Arg -> List(Str)
arg_toolchains = |a|
	match a {
		Toolchain(name) | ToolchainPath(name, _) => [name]
		Opt(_, value) | OptEq(_, value) => arg_toolchains(value)
		_ => []
	}

uses_var : Arg -> Bool
uses_var = |a|
	match a {
		Env(_) | Toolchain(_) | ToolchainPath(_, _) | Rest => Bool.True
		Opt(_, value) | OptEq(_, value) => uses_var(value)
		_ => Bool.False
	}

uses_path : Arg -> Bool
uses_path = |a|
	match a {
		In(_) | Out(_) => Bool.True
		Opt(_, value) | OptEq(_, value) => uses_path(value)
		_ => Bool.False
	}

toolchain_var : Str -> Str
toolchain_var = |name| "SINDRI_TOOLCHAIN_${name.with_ascii_uppercased()}"

plain_word : List(Part) -> Str
plain_word = |parts|
	Str.join_with(
		parts.map(
			|p|
				match p {
					Text(s) => s
					Var(v) => "\$${v}"
				},
		),
		"",
	)

quoted_word : List(Part) -> Str
quoted_word = |parts| {
	(done, pending) =
		parts.fold(
			("", []),
			|(acc, texts), p|
				match p {
					Text(s) => (acc, texts.append(s))
					Var(v) => ("${acc}${flush(texts)}\"\$${v}\"", [])
				},
		)
	word = "${done}${flush(pending)}"
	if (word.is_empty()) Cmd.shell_quote("") else word
}

flush : List(Str) -> Str
flush = |texts| if (texts.is_empty()) "" else Cmd.shell_quote(Str.join_with(texts, ""))

path_components : Str -> List(Str)
path_components = |path| path.split_on("/").drop_if(|c| c.is_empty() or c == ".")

relative : List(Str), Str -> Str
relative = |dir, path|
	if dir.is_empty() or path.starts_with("/") {
		path
	} else {
		target = path_components(path)
		common = count_common(dir, target)
		parts = List.repeat("..", dir.len() - common).concat(target.drop_first(common))
		if (parts.is_empty()) "." else Str.join_with(parts, "/")
	}

count_common : List(Str), List(Str) -> U64
count_common = |a, b|
	match (a, b) {
		([x, .. as xs], [y, .. as ys]) if x == y => 1 + count_common(xs, ys)
		_ => 0
	}

expect
	Cmd.new("echo").arg("a b").arg("it's").arg("\$HOME").arg("").arg("x\ny").shell_line()
		== "'echo' 'a b' 'it'\\''s' '\$HOME' '' 'x\ny'"

expect {
	cmd =
		Cmd.new("tool")
			.flag("--check")
			.opt("--filter", "pkg...")
			.opt_eq("--outfile", "a b")
			.input("src/main.ts")
			.output("dist/app")
			.args([Env("TARGET"), Toolchain("wasmtime"), Opt("--target", Env("TARGET")), OptEq("-Dprefix", Toolchain("zig_cc")), ToolchainPath("rule_scripts", "a b.ts"), Rest])
	(cmd.render()
		== ["tool", "--check", "--filter", "pkg...", "--outfile=a b", "src/main.ts", "dist/app", "\$TARGET", "\$SINDRI_TOOLCHAIN_WASMTIME", "--target", "\$TARGET", "-Dprefix=\$SINDRI_TOOLCHAIN_ZIG_CC", "\$SINDRI_TOOLCHAIN_RULE_SCRIPTS/a b.ts", "\$@"])
		and (cmd.shell_line()
			== "'tool' '--check' '--filter' 'pkg...' '--outfile=a b' 'src/main.ts' 'dist/app' \"\$TARGET\" \"\$SINDRI_TOOLCHAIN_WASMTIME\" '--target' \"\$TARGET\" '-Dprefix='\"\$SINDRI_TOOLCHAIN_ZIG_CC\" \"\$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/a b.ts' \"\$@\"")
		and (Cmd.toolchains_of(cmd.args_of()) == ["wasmtime", "zig_cc", "rule_scripts"])
}

expect {
	cmd =
		Cmd.new("zig")
			.arg("build")
			.in_dir("apps/sindri")
			.args([OptEq("-Drust-ffi", In("dist/libffi.a")), In("apps/sindri/build.zig"), In("apps/sindri"), Out("apps/other/x"), In("./scripts")])
	(cmd.render() == ["zig", "build", "-Drust-ffi=../../dist/libffi.a", "build.zig", ".", "../other/x", "../../scripts"])
		and (cmd.shell_line() == "(cd 'apps/sindri' && 'zig' 'build' '-Drust-ffi=../../dist/libffi.a' 'build.zig' '.' '../other/x' '../../scripts')")
		and (cmd.exec_line() == "cd 'apps/sindri' && exec 'zig' 'build' '-Drust-ffi=../../dist/libffi.a' 'build.zig' '.' '../other/x' '../../scripts'")
		and (Cmd.new("bun").arg("test").input("./scripts").render() == ["bun", "test", "./scripts"])
}

expect {
	build = |aot, flags, deps|
		Cmd.new("bun")
			.arg("build")
			.args(if (aot) [Lit("--aot")] else [])
			.args(flags.map(|f| Lit(f)))
			.args(deps.map(|(option, archive)| OptEq("-D${option}", In(archive))))
			.render()
	(build(Bool.True, ["--minify"], [("ffi", "dist/a.a"), ("z", "dist/z.a")]) == ["bun", "build", "--aot", "--minify", "-Dffi=dist/a.a", "-Dz=dist/z.a"])
		and (build(Bool.False, [], []) == ["bun", "build"])
}

expect
	Cmd.new("bun").input("a.ts").args([OptEq("--outfile", Out("dist/app")), Opt("--map", Out("dist/app.map")), Lit("dist/not-out")]).outputs()
		== ["dist/app", "dist/app.map"]

expect {
	bun = Cmd.new("bun").arg("test")
	(bun.input("a").rest().direct(Sandbox) == Ok(["bun", "test", "a"]))
		and (bun.rest().direct(Workspace) == Ok(["bun", "test"]))
		and (bun.direct(Workspace) == Err(NeedsShell))
		and (bun.input("a").rest().direct(Workspace) == Err(NeedsShell))
		and (bun.rest().arg("x").direct(Workspace) == Err(NeedsShell))
		and (bun.args([Env("X")]).direct(Sandbox) == Err(NeedsShell))
		and (bun.in_dir("pkg").direct(Sandbox) == Err(NeedsShell))
}
