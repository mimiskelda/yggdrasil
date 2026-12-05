app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Bun
import pf.Target

declared_providers = ["DefaultInfo", "FixInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	Attr.check_moved(input, "bun_fmt_check")?
	paths = Bun.paths_or_root(input)?
	Ok(Target.as_fix(Bun.run_target(input, { steps: [Run(Cmd.new("bun").arg("fmt").args(paths.map(|p| In(p))).rest())], extra_env: [] })))
}

with_attrs = |attrs| Rule.with_attrs(Rule.blank_input, attrs)

expect
	[
		with_attrs([]),
		with_attrs([("paths", Array([String("apps"), String("libs")])), ("hermetic", Bool(Bool.True))]),
		with_attrs([("check", Bool(Bool.False))]),
	].map(|input| Bun.commands_of(rule(input)))
		== [
			Ok((Err(NoAction), ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'fmt' '.' \"\$@\"", "--"])),
			Ok((Err(NoAction), ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'fmt' 'apps' 'libs' \"\$@\"", "--"])),
			Err("attribute 'check' is gone: use the `bun_fmt_check` rule for the check"),
		]

expect
	match rule(with_attrs([])) {
		Ok({ providers: [_, { name: "FixInfo", .. }], .. }) => Bool.True
		_ => Bool.False
	}
