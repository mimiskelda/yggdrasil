app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.Buf
import pf.Target

declared_providers = ["DefaultInfo", "CheckInfo"]

rule : Input -> Try(Output, Str)
rule = |input| Ok(Target.as_check(Buf.cached_target(input, [Run(Cmd.new("buf").arg("lint").rest())])))

expect
	match rule({ ..Rule.blank_input, pkg: "proto", name: "lint" }) {
		Ok({ actions: [{ argv: ["/bin/sh", "-c", s, "--"], toolchains: ["buf"], .. }], run_spec: Some({ toolchains: ["buf"], .. }), providers: [_, { name: "CheckInfo", .. }], .. }) =>
			s.ends_with("\nexec 'buf' 'lint' \"\$@\"")
		_ => Bool.False
	}
