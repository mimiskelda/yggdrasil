app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action exposing [Step]
import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Bun
import pf.Target

declared_providers = ["DefaultInfo", "PublishInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	honours_dry_run = Attr.bool_or(input, "dry_run", Bool.False)?
	first = if (honours_dry_run) [] else [refuse_dry_run(input.label)]
	Bun.script_or_entry_target_with(input, first).map_ok(|out| Target.with_marker(out, "PublishInfo"))
}

refuse_dry_run : Str -> Step
refuse_dry_run = |label|
	Run(
		Cmd.new("/bin/sh")
			.arg("-c")
			.arg("if [ \"\${SINDRI_DRY_RUN:-}\" = 1 ]; then echo \"\$0 does not support --dry-run: its script does not honour SINDRI_DRY_RUN (set dry_run #true on the target once it does)\" >&2; exit 2; fi")
			.arg(label),
	)

stack = |attrs| Rule.with_attrs({ ..Rule.blank_input, label: "//stacks/services/draupnir:deploy", pkg: "stacks/services/draupnir" }, attrs)

script_of : Try(Output, Str) -> Str
script_of = |result|
	match Rule.run_spec_of(result) {
		Ok({ entrypoint: ["/bin/sh", "-c", script, "--"], .. }) => script
		_ => ""
	}

expect
	match rule(stack([("script", String("deploy")), ("toolchains", String("pulumi"))])) {
		Ok({ run_spec: Some({ toolchains: ["bun", "pulumi"], .. }), providers: [_, { name: "PublishInfo", .. }], .. }) => Bool.True
		_ => Bool.False
	}

expect
	[
		stack([("script", String("deploy")), ("package_name", String("@mimiskelda/stack-services-draupnir"))]),
		stack([("script", String("deploy")), ("dry_run", Bool(Bool.True))]),
	].map(|input| script_of(rule(input)))
		== [
			Str.join_with(
				[
					"set -eu",
					"cd \"\$SINDRI_WORKSPACE_ROOT\"",
					"'bun' 'install' '--frozen-lockfile' >&2",
					"'/bin/sh' '-c' 'if [ \"\${SINDRI_DRY_RUN:-}\" = 1 ]; then echo \"\$0 does not support --dry-run: its script does not honour SINDRI_DRY_RUN (set dry_run #true on the target once it does)\" >&2; exit 2; fi' '//stacks/services/draupnir:deploy'",
					"'bun' 'run' '--filter' '@mimiskelda/stack-services-draupnir^...' '--if-present' 'build' >&2",
					"cd 'stacks/services/draupnir' && exec 'bun' 'run' 'deploy' \"\$@\"",
				],
				"\n",
			),
			"set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\ncd 'stacks/services/draupnir' && exec 'bun' 'run' 'deploy' \"\$@\"",
		]

expect rule(stack([("dry_run", String("yes"))])) == Err("attribute 'dry_run' must be a boolean")

expect rule(stack([("pass_through_env", Number("1"))])) == Err("attribute 'pass_through_env' must be a string or a list of strings")
