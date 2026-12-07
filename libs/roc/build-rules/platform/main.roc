platform ""
	requires {
		declared_providers : List(Str),
		rule : Rule.Input -> Try(Rule.Output, Str)
	}
	exposes [Action, Attr, Buf, Bun, Cmd, Exec, JsonValue, Npm, Release, Rule, Rust, Target, Terraform, Toolchain, Zig]
	packages {}
	provides { "sindri_rule": rule_for_host }
	targets: {
		inputs_dir: "targets/",
		wasm32: {
			inputs: ["host.wasm", app],
			output: Shared,
			exports: ["sindri_alloc", "sindri_eval"],
		},
	}

import Rule
import Attr
import Target
import JsonValue
import Bun
import Buf
import Terraform
import Toolchain
import Cmd
import Action
import Exec
import Npm
import Release
import Rust
import Zig

rule_for_host : List(U8) -> List(U8)
rule_for_host = |input_json| Rule.run(input_json, rule, declared_providers)
