app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Target
import pf.Toolchain

declared_providers = ["DefaultInfo", "CheckInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	Attr.always_checks(input, "roc_format_check")?
	Toolchain.format_target(input, "roc", Check).map_ok(Target.as_check)
}

expect
	match rule({ ..Rule.blank_input, srcs: ["a"], src_artifact_ids: [1] }) {
		Ok({ run_spec: Some({ entrypoint, toolchains: ["roc"], .. }), providers: [_, { name: "CheckInfo", .. }], .. }) =>
			entrypoint == ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\nexec 'roc' 'fmt' '--check' 'a' \"\$@\"", "--"]
		_ => Bool.False
	}

expect
	rule(Rule.with_attrs({ ..Rule.blank_input, srcs: ["a"], src_artifact_ids: [1] }, [("check", Bool(Bool.True))]))
		== Err("`roc_format_check` always checks; remove `check`")
