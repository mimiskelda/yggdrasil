app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.Bun
import pf.Target

declared_providers = ["DefaultInfo", "AllPackagesInfo"]

rule : Input -> Try(Output, Str)
rule = |input|
	Ok(Target.as_all_packages(Bun.run_target(input, { steps: [StopUnlessArgs, Run(Cmd.new("bun").arg("install").flag("--frozen-lockfile").rest())], extra_env: [] })))

expect
	Rule.run_spec_of(rule(Rule.blank_input)).map_ok(|s| s.entrypoint)
		== Ok(["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\n[ \"\$#\" -gt 0 ] || exit 0\nexec 'bun' 'install' '--frozen-lockfile' \"\$@\"", "--"])
