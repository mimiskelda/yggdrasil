app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action
import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.Target
import pf.Zig

declared_providers = ["DefaultInfo", "TestInfo"]

rule : Input -> Try(Output, Str)
rule = |input| Zig.target(input, { step: "test", archive: "", install: NoInstall }).map_ok(|out| Target.on_target(Target.as_test(out)))

expect {
	zig = Cmd.new("zig").arg("build").in_dir("libs/zig/kdl")
	steps = [Scratch(["HOME", "ZIG_GLOBAL_CACHE_DIR"]), AbsolutePath, Run(zig.flag("--fetch")), Run(zig.args([Lit("test"), Lit("--summary"), Lit("all")]))]
	match rule({ ..Rule.blank_input, pkg: "libs/zig/kdl", name: "test" }) {
		Ok({ actions: [action], .. }) => action.argv == Action.render(steps, Sandbox)
		_ => Bool.False
	}
}

expect {
	kdl = { ..Rule.blank_input, pkg: "libs/zig/kdl", name: "test" }
	[kdl, Rule.with_attrs(kdl, [("hermetic", Bool(Bool.False))])].map(|input| rule(input).map_ok(|out| (out.actions.len(), out.providers.contains(Target.test_info))))
		== [Ok((1, Bool.True)), Ok((0, Bool.True))]
}

expect {
	kdl = { ..Rule.blank_input, pkg: "libs/zig/kdl", name: "test" }
	[kdl, Rule.with_attrs(kdl, [("hermetic", Bool(Bool.False))])].map(|input| Rule.execs_of(rule(input)))
		== [Ok([Target, Target]), Ok([Target])]
}
