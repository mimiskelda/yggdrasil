app [declared_providers, rule] { pf: platform "../../platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Target

declared_providers = ["DefaultInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	entrypoint = Attr.string_list(input, "entrypoint")?
	Ok(Target.run_target(input, { entrypoint, pass_through_env: ["PATH"], externals: [], toolchains: [] }))
}
