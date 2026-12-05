app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.Bun

declared_providers = ["DefaultInfo", "CheckInfo", "WorkspaceInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	paths = Bun.paths_or_root(input)?
	Ok(Bun.workspace_check(input, [Run(Cmd.new("bun").arg("fmt").flag("--check").args(paths.map(|p| In(p))).rest())]))
}

with_attrs = |attrs| Rule.with_attrs(Rule.blank_input, attrs)

expect
	[with_attrs([]), with_attrs([("paths", Array([String("apps"), String("libs/ts")]))])].map(|input| Bun.commands_of(rule(input)))
		== [
			Ok((Err(NoAction), ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'fmt' '--check' '.' \"\$@\"", "--"])),
			Ok((Err(NoAction), ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'fmt' '--check' 'apps' 'libs/ts' \"\$@\"", "--"])),
		]

expect
	rule(with_attrs([])).map_ok(|out| out.providers.map(|p| p.name)) == Ok(["DefaultInfo", "CheckInfo", "WorkspaceInfo"])
