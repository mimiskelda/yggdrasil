app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Target

declared_providers = ["DefaultInfo", "TestInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	entrypoint = Attr.string_list(input, "entrypoint")?
	if entrypoint.is_empty() {
		Err("attribute 'entrypoint' must not be empty")
	} else {
		pass_through_env = Attr.optional_string_list(input, "pass_through_env")?
		Ok(Target.as_test(Target.run_target(input, { entrypoint, pass_through_env, externals: [], toolchains: [] })))
	}
}

with_attrs = |attrs| Rule.with_attrs({ ..Rule.blank_input, srcs: ["s.sh"], src_artifact_ids: [9] }, attrs)

expect
	[
		with_attrs([("entrypoint", Array([String("/bin/sh"), String("-c"), String("true")]))]),
		with_attrs([]),
		with_attrs([("entrypoint", Array([]))]),
	].map(|input| rule(input))
		== [
			Ok(Target.as_test(Target.run_target(with_attrs([]), { entrypoint: ["/bin/sh", "-c", "true"], pass_through_env: [], externals: [], toolchains: [] }))),
			Err("missing required attribute 'entrypoint'"),
			Err("attribute 'entrypoint' must not be empty"),
		]
