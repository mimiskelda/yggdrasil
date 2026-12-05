app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [EnvVar, Input, Output]
import pf.Attr
import pf.Target

declared_providers = ["DefaultInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	cmd = required_cmd(input)?
	outs_key =
		match (Attr.get(input, "outs"), Attr.get(input, "out")) {
			(Ok(_), _) => Ok("outs")
			(_, Ok(_)) => Ok("out")
			_ => Err("missing required attribute 'outs' (or 'out')")
		}
	outs = Attr.string_list(input, outs_key?)?.map(|o| Target.qualify(input, o))
	env = override_env([{ key: "PATH", value: "/usr/bin:/bin" }], Attr.optional_string_list(input, "env")?)?
	toolchains = Attr.optional_string_list(input, "toolchains")?
	Ok({
		depsets: [Target.inputs_depset(input), { direct: [], generated: outs, transitive: [] }],
		actions: [
			{
				argv: ["/bin/sh", "-c", cmd],
				env,
				input_depset: 0,
				outputs: outs,
				platform_properties: [],
				toolchains,
				exec: Any,
			},
		],
		run_spec: None,
		providers: [
			{
				name: "DefaultInfo",
				fields: [
					{ key: "files", value: Depset(1) },
					{ key: "outputs", value: StringList(outs) },
				],
			},
		],
		externals: [],
	})
}

required_cmd : Input -> Try(Str, Str)
required_cmd = |input|
	match Attr.strict_string(input, "cmd") {
		Ok(s) => Ok(s)
		Err(Absent) => Err("missing required attribute 'cmd'")
		Err(NotAString) => Err("attribute 'cmd' must be a string")
	}

override_env : List(EnvVar), List(Str) -> Try(List(EnvVar), Str)
override_env = |env, entries|
	entries.fold_try(
		env,
		|acc, entry|
			match entry.split_first("=") {
				Ok({ before: key, after: value }) =>
					if acc.any(|e| e.key == key) {
						Ok(acc.map(|e| if (e.key == key) { key, value } else e))
					} else {
						Ok(acc.append({ key, value }))
					}
				Err(_) => Err("attribute 'env' entries must be KEY=VALUE, got '${entry}'")
			},
	)

gen = |attrs|
	Rule.with_attrs(
		{
			..Rule.blank_input,
			pkg: "pkg",
			srcs: ["in.txt"],
			src_artifact_ids: [21],
			deps: [{ label: "//d:d", providers: [{ name: "DefaultInfo", fields: [{ key: "files", value: Depset(4) }] }] }],
		},
		attrs,
	)

action_of : Try(Output, Str) -> Try(Rule.Action, Str)
action_of = |result|
	match result {
		Ok({ actions: [action], .. }) => Ok(action)
		Ok(_) => Err("expected one action")
		Err(msg) => Err(msg)
	}

expect
	rule(gen([("cmd", String("cp pkg/in.txt pkg/out.txt")), ("outs", Array([String("out.txt"), String("pkg/b.txt")]))]))
		== Ok({
			depsets: [{ direct: [21], generated: [], transitive: [4] }, { direct: [], generated: ["pkg/out.txt", "pkg/b.txt"], transitive: [] }],
			actions: [
				{
					argv: ["/bin/sh", "-c", "cp pkg/in.txt pkg/out.txt"],
					env: [{ key: "PATH", value: "/usr/bin:/bin" }],
					input_depset: 0,
					outputs: ["pkg/out.txt", "pkg/b.txt"],
					platform_properties: [],
					toolchains: [],
					exec: Any,
				},
			],
			run_spec: None,
			providers: [{ name: "DefaultInfo", fields: [{ key: "files", value: Depset(1) }, { key: "outputs", value: StringList(["pkg/out.txt", "pkg/b.txt"]) }] }],
			externals: [],
		})

expect {
	action = action_of(
		rule(
			gen([
				("cmd", String("x")),
				("out", String("ignored")),
				("outs", String("used")),
				("env", Array([String("FOO=a=b"), String("PATH=/opt/bin"), String("0123456789abcdef_A=1"), String("0123456789abcdef_B=2"), String("FOO=c")])),
				("toolchains", Array([String("bun"), String("zig")])),
			]),
		),
	)
	action.map_ok(|a| (a.outputs, a.env, a.toolchains))
		== Ok((
			["pkg/used"],
			[{ key: "PATH", value: "/opt/bin" }, { key: "FOO", value: "c" }, { key: "0123456789abcdef_A", value: "1" }, { key: "0123456789abcdef_B", value: "2" }],
			["bun", "zig"],
		))
}

expect
	[
		gen([("cmd", String("x")), ("out", String("o")), ("toolchains", String("bun"))]),
		gen([]),
		gen([("cmd", Array([String("x")])), ("outs", String("o"))]),
		gen([("cmd", String("x"))]),
		gen([("cmd", String("x")), ("outs", Array([Number("1")]))]),
		gen([("cmd", String("x")), ("outs", String("o")), ("env", String("NOEQUALS"))]),
		gen([("cmd", String("x")), ("outs", String("o")), ("toolchains", Bool(Bool.True))]),
	].map(|input| action_of(rule(input)).map_ok(|a| a.toolchains))
		== [
			Ok(["bun"]),
			Err("missing required attribute 'cmd'"),
			Err("attribute 'cmd' must be a string"),
			Err("missing required attribute 'outs' (or 'out')"),
			Err("attribute 'outs' must be a string or a list of strings"),
			Err("attribute 'env' entries must be KEY=VALUE, got 'NOEQUALS'"),
			Err("attribute 'toolchains' must be a string or a list of strings"),
		]

expect
	rule(gen([("cmd", String("cp pkg/in.txt pkg/out.txt")), ("outs", Array([String("out.txt")]))])).map_ok(|out| Str.from_utf8(Rule.encode_output(out)))
		== Ok(
			Ok(
				\\{"depsets":[{"direct":[21],"generated":[],"transitive":[4]},{"direct":[],"generated":["pkg/out.txt"],"transitive":[]}],"actions":[{"argv":["/bin/sh","-c","cp pkg/in.txt pkg/out.txt"],"env":[{"key":"PATH","value":"/usr/bin:/bin"}],"input_depset":0,"outputs":["pkg/out.txt"],"platform_properties":[],"toolchains":[]}],"run_spec":null,"providers":[{"name":"DefaultInfo","fields":[{"key":"files","value":{"type":"depset","value":1}},{"key":"outputs","value":{"type":"string_list","value":["pkg/out.txt"]}}]}],"externals":[]}
			),
		)
