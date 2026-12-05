app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Target
import pf.Toolchain

declared_providers = ["DefaultInfo", "FixInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	Attr.check_moved(input, "zig_fmt_check")?
	Toolchain.format_target(input, "zig", Write).map_ok(Target.as_fix)
}

expect
	match rule({ ..Rule.blank_input, srcs: ["a"], src_artifact_ids: [1] }) {
		Ok({ run_spec: Some({ entrypoint, toolchains: ["zig"], .. }), providers: [_, { name: "FixInfo", .. }], .. }) =>
			entrypoint == ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\nexec 'zig' 'fmt' 'a' \"\$@\"", "--"]
		_ => Bool.False
	}

expect
	rule(Rule.with_attrs({ ..Rule.blank_input, srcs: ["a"], src_artifact_ids: [1] }, [("check", Bool(Bool.True))]))
		== Err("attribute 'check' is gone: use the `zig_fmt_check` rule for the check")
