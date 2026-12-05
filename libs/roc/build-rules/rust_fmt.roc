app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Cmd
import pf.Rust
import pf.Target
import pf.Toolchain

declared_providers = ["DefaultInfo", "FixInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	Attr.check_moved(input, "rust_fmt_check")?
	cmd = fmt_cmd(input)?
	Ok(Target.as_fix(Toolchain.run_target(input, "rust", [Run(cmd)])))
}

fmt_cmd : Input -> Try(Cmd, Str)
fmt_cmd = |input| {
	srcs = Rust.rustfmt_srcs(input)?
	Ok(Rust.rustfmt_cmd.args(srcs.map(|p| In(p))).rest())
}

test_input = |attrs| Rule.with_attrs({ ..Rule.blank_input, pkg: "libs/rust/greet", name: "fmt", srcs: ["src/lib.rs", "src/a.rs"], src_artifact_ids: [1, 2] }, attrs)

expect
	fmt_cmd(test_input([])).map_ok(Cmd.render) == Ok(["rustfmt", "--config-path", "rustfmt.toml", "libs/rust/greet/src/lib.rs", "libs/rust/greet/src/a.rs", "\$@"])

expect
	match rule(test_input([])) {
		Ok({ actions: [], run_spec: Some({ entrypoint, toolchains: ["rust"], .. }), providers: [_, { name: "FixInfo", .. }], .. }) =>
			entrypoint == ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\nexec 'rustfmt' '--config-path' 'rustfmt.toml' 'libs/rust/greet/src/lib.rs' 'libs/rust/greet/src/a.rs' \"\$@\"", "--"]
		_ => Bool.False
	}

expect
	(rule({ ..Rule.blank_input, name: "fmt" }) == Err("attribute 'srcs' must name at least one file"))
		and (rule({ ..test_input([]), srcs: ["Cargo.toml", "src/lib.rs"] }) == Err("attribute 'srcs' must name only .rs files, got 'libs/rust/greet/Cargo.toml'"))
		and (rule(test_input([("check", Bool(Bool.True))])) == Err("attribute 'check' is gone: use the `rust_fmt_check` rule for the check"))
