app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action
import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.Rust
import pf.Target

declared_providers = ["DefaultInfo", "CheckInfo"]

rule : Input -> Try(Output, Str)
rule = |input| Ok(Target.as_check(Rust.cached_target(input, { target: Host, runtime: NoRuntime, deps: NoDeps, steps: [Rust.all_members_present, RunTo(metadata, Lit("/dev/null")), Run(Cmd.new("echo").arg("Cargo.lock matches the workspace manifests"))] })))

metadata : Cmd
metadata = Rust.cargo("metadata").args([Lit("--locked"), Opt("--format-version", Lit("1"))])

expect
	match rule({ ..Rule.blank_input, name: "cargo-lock", src_artifact_ids: [4, 5], deps: [{ label: "//:cargo-workspace", providers: [{ name: "DefaultInfo", fields: [{ key: "files", value: Depset(2) }] }] }] }) {
		Ok({ actions: [action], depsets: [inputs, ..], providers: [_, { name: "CheckInfo", .. }], .. }) =>
			(action.argv == Action.render(Rust.prelude(Host, NoRuntime).concat([Rust.all_members_present, RunTo(metadata, Lit("/dev/null")), Run(Cmd.new("echo").arg("Cargo.lock matches the workspace manifests"))]), Sandbox))
				and (Action.render([RunTo(metadata, Lit("/dev/null"))], Sandbox) == ["/bin/sh", "-c", "set -eu\n'cargo_offline' 'metadata' '--locked' '--format-version' '1' >'/dev/null'", "--"])
				and (action.outputs == [])
				and (action.toolchains == ["rust", "cargo_crates", "zig"])
				and (inputs == { direct: [4, 5], generated: [], transitive: [2] })
		_ => Bool.False
	}
