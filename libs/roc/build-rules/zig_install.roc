app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action
import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.JsonValue
import pf.Attr
import pf.Target
import pf.Zig

declared_providers = ["DefaultInfo", "ZigPrefixInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	step = Attr.required_string(input, "step")?
	option = Attr.required_string(input, "option")?
	outs = Attr.string_list(input, "outs")?
	args = Attr.optional_string_list(input, "flags")?
	if outs.is_empty() {
		Err("attribute 'outs' must name at least one file")
	} else {
		Zig.target(input, { step, archive: "", install: Install({ option, outs, args }) }).map_ok(|out| Target.on_target_if(out, Zig.native_flags(args)))
	}
}

curl_attrs : List((Str, JsonValue))
curl_attrs = [("step", String("c-libs")), ("option", String("curl-prebuilt")), ("outs", Array([String("lib/libcurl.a")])), ("flags", Array([String("-Dcpu=baseline")]))]

install_cmd : Cmd
install_cmd = Cmd.new("zig").arg("build").args([Lit("c-libs"), Lit("--summary"), Lit("all"), Lit("--prefix"), Lit("c-libs"), Lit("-Dcpu=baseline")]).in_dir("libs/zig/curl")

curl_input : Input
curl_input = Rule.with_attrs({ ..Rule.blank_input, pkg: "libs/zig/curl", name: "c-libs" }, curl_attrs)

expect
	match rule(curl_input) {
		Ok({ actions: [action], providers: [_, prefix], run_spec: None, .. }) =>
			(action.argv == Action.render(Zig.prelude([]).concat([Run(Zig.fetch("libs/zig/curl")), Run(install_cmd)]), Sandbox))
				and (action.outputs == ["libs/zig/curl/c-libs/lib/libcurl.a"])
				and (prefix == Zig.prefix_info("curl-prebuilt", "libs/zig/curl/c-libs"))
		_ => Bool.False
	}

expect
	match rule(Rule.with_attrs(curl_input, curl_attrs.append(("hermetic", Bool(Bool.False))))) {
		Ok({ actions: [_], run_spec: None, .. }) => Bool.True
		_ => Bool.False
	}

expect
	match rule(curl_input) {
		Ok({ providers, .. }) =>
			match Zig.target({ ..Rule.blank_input, pkg: "apps/app", name: "test", deps: [{ label: "//libs/zig/curl:c-libs", providers }] }, { step: "test", archive: "", install: NoInstall }) {
				Ok({ actions: [action], run_spec: Some(spec), .. }) =>
					(action.argv == Action.render(Zig.prelude([]).concat([Run(Zig.fetch("apps/app")), Run(Zig.build("apps/app", "test").args([Lit("-Dcurl-prebuilt=../../libs/zig/curl/c-libs")]))]), Sandbox))
						and (spec.entrypoint == Action.render([StopUnlessArgs, Run(Zig.build("apps/app", "test").rest())], Workspace))
				_ => Bool.False
			}
		_ => Bool.False
	}

expect
	[
		[("option", String("o")), ("outs", Array([String("a")]))],
		[("step", String("s")), ("outs", Array([String("a")]))],
		[("step", String("s")), ("option", String("o"))],
		[("step", String("s")), ("option", String("o")), ("outs", Array([]))],
	].map(|attrs| rule(Rule.with_attrs({ ..Rule.blank_input, pkg: "p", name: "n" }, attrs)).is_ok())
		== [Bool.False, Bool.False, Bool.False, Bool.False]

expect
	[
		curl_attrs,
		curl_attrs.drop_last(1).append(("flags", Array([String("-Dcpu=baseline"), String("-Dtarget=aarch64-macos.15.0")]))),
		curl_attrs.drop_last(1).append(("flags", Array([String("-Dtarget=x86_64-linux-musl")]))),
	].map(|attrs| Rule.execs_of(rule(Rule.with_attrs(curl_input, attrs))))
		== [Ok([Target]), Ok([Target]), Ok([Any])]
