app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action exposing [Step]
import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.Target
import pf.Toolchain

declared_providers = ["DefaultInfo", "CheckInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	steps = check_steps(input)?
	Ok(Target.as_check(Toolchain.run_target(input, "roc", steps)))
}

check_steps : Input -> Try(List(Step), Str)
check_steps = |input| {
	srcs = Toolchain.src_args(input)?
	Ok([RunEach(Cmd.new("roc").arg("check"), srcs.map(|p| In(p)).append(Rest))])
}

pkg : Input
pkg = { ..Rule.blank_input, pkg: "libs/roc/rules", srcs: ["a.roc", "platform/b.roc"], src_artifact_ids: [1, 2] }

expect {
	expected = Str.join_with(
		[
			"set -eu",
			"cd \"\$SINDRI_WORKSPACE_ROOT\"",
			"sindri_status=0",
			"for sindri_each in 'libs/roc/rules/a.roc' 'libs/roc/rules/platform/b.roc' \"\$@\"; do",
			"  'roc' 'check' \"\$sindri_each\" || { printf '%s failed for %s\\n' 'roc check' \"\$sindri_each\" >&2; sindri_status=1; }",
			"done",
			"[ \"\$sindri_status\" -eq 0 ] || exit \"\$sindri_status\"",
		],
		"\n",
	)
	check_steps(pkg).map_ok(|steps| Action.render(steps, Workspace)) == Ok(["/bin/sh", "-c", expected, "--"])
}

expect
	match rule(pkg) {
		Ok({ run_spec: Some({ entrypoint, toolchains: ["roc"], .. }), providers: [_, { name: "CheckInfo", .. }], .. }) =>
			(Ok(entrypoint) == check_steps(pkg).map_ok(|steps| Action.render(steps, Workspace)))
				and (rule(Rule.blank_input) == Err("attribute 'srcs' must name at least one file"))
		_ => Bool.False
	}
