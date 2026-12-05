app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action
import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Target
import pf.Zig

declared_providers = ["DefaultInfo", "ZigCacheInfo"]

rule : Input -> Try(Output, Str)
rule = |input| Zig.target(input, { step: Attr.string_or(input, "step", "test"), archive: Target.qualify(input, "${input.name}.tar.xz"), install: NoInstall })

expect {
	zig = Cmd.new("zig").arg("build").in_dir("libs/zig/curl")
	steps = [
		Scratch(["HOME", "ZIG_GLOBAL_CACHE_DIR"]),
		AbsolutePath,
		Run(zig.flag("--fetch")),
		Run(zig.args([Lit("test"), Lit("--summary"), Lit("all")])),
		Script(["rm -rf \"\$ZIG_GLOBAL_CACHE_DIR/tmp\""], []),
		Tar("\$ZIG_GLOBAL_CACHE_DIR", Out("libs/zig/curl/zig-cache.tar.xz")),
	]
	match rule({ ..Rule.blank_input, pkg: "libs/zig/curl", name: "zig-cache" }) {
		Ok({ actions: [action], providers: [_, cache], .. }) =>
			(action.argv == Action.render(steps, Sandbox))
				and (action.outputs == ["libs/zig/curl/zig-cache.tar.xz"])
				and (cache == Zig.cache_info("libs/zig/curl/zig-cache.tar.xz"))
		_ => Bool.False
	}
}
