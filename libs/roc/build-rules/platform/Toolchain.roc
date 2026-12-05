import Action exposing [Step]
import Cmd exposing [Arg]
import Rule exposing [Input, Output]
import Target

Toolchain :: [].{

	run_target : Input, Str, List(Step) -> Output
	run_target = |input, tool, steps| target(input, tool, Action.render(steps, Workspace))

	src_args : Input -> Try(List(Str), Str)
	src_args = |input|
		if input.srcs.is_empty() {
			Err("attribute 'srcs' must name at least one file")
		} else {
			Ok(Target.src_exec_paths(input))
		}

	format_cmd : Input, Str, [Write, Check] -> Try(Cmd, Str)
	format_cmd = |input, tool, mode| {
		srcs = Toolchain.src_args(input)?
		flags = if (mode == Check) [Lit("--check")] else []
		Ok(Cmd.new(tool).arg("fmt").args(flags).args(srcs.map(|p| In(p))).rest())
	}

	format_target : Input, Str, [Write, Check] -> Try(Output, Str)
	format_target = |input, tool, mode| {
		cmd = Toolchain.format_cmd(input, tool, mode)?
		Ok(Toolchain.run_target(input, tool, [Run(cmd)]))
	}
}

target : Input, Str, List(Str) -> Output
target = |input, tool, entrypoint|
	Target.run_target(
		input,
		{
			entrypoint,
			pass_through_env: ["PATH", "HOME", "TMPDIR", "TERM", "NO_COLOR", "XDG_CACHE_HOME", "SINDRI_*", "ZIG_*"],
			externals: [],
			toolchains: [tool],
		},
	)

pkg : Input
pkg = { ..Rule.blank_input, pkg: "libs/zig/kdl", srcs: ["build.zig", "src/root.zig"], src_artifact_ids: [1, 2] }

expect
	(Toolchain.format_cmd(pkg, "zig", Write).map_ok(Cmd.render) == Ok(["zig", "fmt", "libs/zig/kdl/build.zig", "libs/zig/kdl/src/root.zig", "\$@"]))
		and (Toolchain.format_cmd(pkg, "roc", Check).map_ok(Cmd.render) == Ok(["roc", "fmt", "--check", "libs/zig/kdl/build.zig", "libs/zig/kdl/src/root.zig", "\$@"]))
		and (Toolchain.format_cmd(Rule.blank_input, "zig", Check).map_ok(Cmd.render) == Err("attribute 'srcs' must name at least one file"))

expect {
	spec_of = |result| Rule.run_spec_of(result).map_ok(|s| (s.entrypoint, s.toolchains, s.input_depset))
	expected = "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\nexec 'roc' 'fmt' '--check' 'libs/zig/kdl/build.zig' 'libs/zig/kdl/src/root.zig' \"\$@\""
	(spec_of(Toolchain.format_target(pkg, "roc", Check)) == Ok((["/bin/sh", "-c", expected, "--"], ["roc"], 0)))
		and (Toolchain.format_target(Rule.blank_input, "zig", Check) == Err("attribute 'srcs' must name at least one file"))
}

expect
	match Toolchain.run_target({ ..Rule.blank_input, srcs: ["a.zig"], src_artifact_ids: [3] }, "zig", [Run(Cmd.new("zig").rest())]) {
		{ depsets: [{ direct: [3], generated: [], transitive: [] }], run_spec: Some({ entrypoint: ["zig"], pass_through_env, toolchains: ["zig"], .. }), .. } =>
			pass_through_env.contains("SINDRI_*") and pass_through_env.contains("ZIG_*")
		_ => Bool.False
	}
