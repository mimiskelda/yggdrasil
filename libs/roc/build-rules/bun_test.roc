app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action exposing [Step]
import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Bun
import pf.Target

declared_providers = ["DefaultInfo", "TestInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	steps = test_steps(input)?
	hermetic = Bun.hermetic(input)?
	extra_env = Attr.optional_string_list(input, "pass_through_env")?
	if hermetic and !extra_env.is_empty() {
		Err("`pass_through_env` needs `hermetic #false`: a cached test runs without host variables")
	} else {
		Ok(Target.as_test(Bun.cached_or_run(input, hermetic, { steps, install: Bool.True, extra_outputs: [], extra_env: ["XDG_*"].concat(extra_env) })))
	}
}

test_steps : Input -> Try(List(Step), Str)
test_steps = |input| {
	paths = Attr.optional_string_list(input, "paths")?
	exclude = Attr.optional_string_list(input, "exclude")?
	if !paths.is_empty() {
		Ok([Run(Cmd.new("bun").arg("test").args(exclude.map(|p| OptEq("--path-ignore-patterns", Lit(p)))).args(paths.map(|p| In(as_path(p)))).rest())])
	} else {
		pkg = Attr.string(input, "package_name").map_err(|_| "`bun_test` needs `paths` or `package_name`; `./sindri test //...` runs every package's tests")?
		Ok([
			Run(Cmd.new("bun").arg("run").opt("--filter", "${pkg}...").arg("build")),
			Run(Cmd.new("bun").arg("run").opt("--filter", pkg).arg("test").rest()),
		])
	}
}

as_path : Str -> Str
as_path = |path| if (path.starts_with("/") or path.starts_with("./")) path else "./${path}"

with_attrs = |attrs| Rule.with_attrs(Rule.blank_input, attrs)

result_pkg = ("package_name", String("@mimiskelda/result"))

commands = |input| test_steps(input).map_ok(
	|steps| steps.map(
		|s| match s {
			Run(cmd) => cmd.render()
			_ => []
		},
	),
)

expect
	[
		with_attrs([result_pkg, ("paths", Array([String(".github/actions"), String("./tools"), String("/abs")]))]),
		with_attrs([("paths", String("tools")), ("exclude", Array([String("tools/a.test.ts"), String("tools/b/**")]))]),
		with_attrs([result_pkg]),
		with_attrs([]),
	].map(commands)
		== [
			Ok([["bun", "test", "./.github/actions", "./tools", "/abs", "\$@"]]),
			Ok([["bun", "test", "--path-ignore-patterns=tools/a.test.ts", "--path-ignore-patterns=tools/b/**", "./tools", "\$@"]]),
			Ok([["bun", "run", "--filter", "@mimiskelda/result...", "build"], ["bun", "run", "--filter", "@mimiskelda/result", "test", "\$@"]]),
			Err("`bun_test` needs `paths` or `package_name`; `./sindri test //...` runs every package's tests"),
		]

expect {
	steps = [Run(Cmd.new("bun").arg("test").input("./a").rest())]
	match (rule(with_attrs([("paths", String("a"))])), rule(with_attrs([("paths", String("a")), ("hermetic", Bool(Bool.False))]))) {
		(Ok({ actions: [action], run_spec: Some(cached), .. }), Ok({ actions: [], run_spec: Some(workspace), .. })) =>
			(action.argv == Action.render(Bun.action_prelude(Bool.True).concat(steps), Sandbox))
				and (workspace.entrypoint == ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'test' './a' \"\$@\"", "--"])
				and !cached.pass_through_env.contains("XDG_*")
				and workspace.pass_through_env.contains("XDG_*")
		_ => Bool.False
	}
}

expect rule(with_attrs([("hermetic", Number("0")), ("paths", String("a"))])) == Err("attribute 'hermetic' must be a boolean")

expect {
	env = ("pass_through_env", Array([String("SINDRI_ROC"), String("SINDRI_BUN")]))
	match rule(with_attrs([("paths", String("a")), ("hermetic", Bool(Bool.False)), env])) {
		Ok({ run_spec: Some(spec), .. }) =>
			spec.pass_through_env.contains("SINDRI_ROC")
				and spec.pass_through_env.contains("SINDRI_BUN")
				and spec.pass_through_env.contains("XDG_*")
				and (rule(with_attrs([("paths", String("a")), env])) == Err("`pass_through_env` needs `hermetic #false`: a cached test runs without host variables"))
		_ => Bool.False
	}
}

expect
	[
		with_attrs([("paths", String("a"))]),
		with_attrs([result_pkg]),
		with_attrs([result_pkg, ("hermetic", Bool(Bool.False))]),
	].map(|input| rule(input).map_ok(|out| out.providers.contains(Target.test_info)))
		== [Ok(Bool.True), Ok(Bool.True), Ok(Bool.True)]
