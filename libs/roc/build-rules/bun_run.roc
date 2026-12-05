app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Bun

declared_providers = ["DefaultInfo"]

rule : Input -> Try(Output, Str)
rule = Bun.script_or_entry_target

regent = |attrs| Rule.with_attrs({ ..Rule.blank_input, pkg: "apps/regent" }, attrs)

script_of : Try(Output, Str) -> Str
script_of = |result|
	match Rule.run_spec_of(result) {
		Ok({ entrypoint: ["/bin/sh", "-c", script, "--"], .. }) => script
		_ => ""
	}

expect
	[
		regent([("script", String("build")), ("entry_point", String("cli.ts"))]),
		{ ..regent([("script", Array([String("build")]))]), pkg: "" },
		regent([("entry_point", String("cli.ts"))]),
		regent([]),
	].map(|input| script_of(rule(input)))
		== [
			"set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\ncd 'apps/regent' && exec 'bun' 'run' 'build' \"\$@\"",
			"set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'run' 'build' \"\$@\"",
			"set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'apps/regent/cli.ts' \"\$@\"",
			"set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' \"\$@\"",
		]

expect
	[
		regent([("entry_point", String("cli.ts")), ("package_name", String("@mimiskelda/regent-cli"))]),
		regent([("script", String("build")), ("package_name", String("@mimiskelda/regent-cli"))]),
	].map(|input| script_of(rule(input)))
		== [
			"set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\n'bun' 'run' '--filter' '@mimiskelda/regent-cli^...' '--if-present' 'build' >&2\nexec 'bun' 'apps/regent/cli.ts' \"\$@\"",
			"set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\n'bun' 'run' '--filter' '@mimiskelda/regent-cli^...' '--if-present' 'build' >&2\ncd 'apps/regent' && exec 'bun' 'run' 'build' \"\$@\"",
		]

expect rule(regent([("pass_through_env", Number("1"))])) == Err("attribute 'pass_through_env' must be a string or a list of strings")

expect rule(regent([("package_name", Array([String("a")]))])) == Err("attribute 'package_name' must be a string")

expect
	Rule.run_spec_of(rule(regent([("pass_through_env", Array([String("GITHUB_*"), String("GH_TOKEN")]))])))
		.map_ok(|spec| spec.pass_through_env)
		== Ok(Bun.pass_through_env.concat(["GITHUB_*", "GH_TOKEN"]))

expect
	[
		regent([("toolchains", String("pulumi"))]),
		regent([]),
	].map(|input| Rule.run_spec_of(rule(input)).map_ok(|spec| spec.toolchains))
		== [Ok(["bun", "pulumi"]), Ok(["bun"])]
