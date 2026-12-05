app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Target

declared_providers = ["DefaultInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	out_raw =
		match Attr.strict_string(input, "out") {
			Ok(s) => Ok(s)
			Err(Absent) => Ok("${input.name}.concat")
			Err(NotAString) => Err("attribute 'out' must be a string")
		}
	out_path = Target.qualify(input, out_raw?)
	Ok({
		depsets: [Target.inputs_depset(input), { direct: [], generated: [out_path], transitive: [] }],
		actions: [
			{
				argv: ["/bin/sh", "-c", "out=\"\$1\"\nshift\ncat \"\$@\" > \"\$out\"", "--", out_path].concat(Target.input_exec_paths(input)),
				env: [{ key: "PATH", value: "/usr/bin:/bin" }],
				input_depset: 0,
				outputs: [out_path],
				platform_properties: [],
				toolchains: [],
				exec: Any,
			},
		],
		run_spec: None,
		providers: [
			{
				name: "DefaultInfo",
				fields: [
					{ key: "files", value: Depset(1) },
					{ key: "output", value: String(out_path) },
				],
			},
		],
		externals: [],
	})
}

files_dep = |label, id| { label, providers: [Target.default_info(id)] }

bundle = {
	..Rule.blank_input,
	pkg: "docs",
	name: "bundle",
	srcs: ["z.md", "a.md"],
	src_artifact_ids: [30, 31],
	deps: [files_dep("//x:x", 8), { label: "//y:y", providers: [] }, files_dep("//w:w", 2)],
	depset_files: [
		{ key: 2, value: ["w/1.md", "docs/a.md", "x/1.md"] },
		{ key: 8, value: ["x/1.md", "x/2.md"] },
	],
}

expect
	match rule(bundle) {
		Ok(out) =>
			(out.actions.map(|a| a.argv)
				== [["/bin/sh", "-c", "out=\"\$1\"\nshift\ncat \"\$@\" > \"\$out\"", "--", "docs/bundle.concat", "x/1.md", "x/2.md", "w/1.md", "docs/a.md", "docs/z.md"]])
				and (out.depsets == [{ direct: [30, 31], generated: [], transitive: [8, 2] }, { direct: [], generated: ["docs/bundle.concat"], transitive: [] }])
				and (out.actions.map(|a| a.outputs) == [["docs/bundle.concat"]])
				and (out.providers == [{ name: "DefaultInfo", fields: [{ key: "files", value: Depset(1) }, { key: "output", value: String("docs/bundle.concat") }] }])
		Err(_) => Bool.False
	}

expect
	[
		Rule.with_attrs(bundle, [("out", String("docs/all.md"))]),
		Rule.with_attrs(bundle, [("out", String("all.md"))]),
		{ ..bundle, pkg: "" },
		Rule.with_attrs(bundle, [("out", Array([String("a")]))]),
	].map(|input| rule(input).map_ok(|out| out.actions.map(|a| a.outputs)))
		== [Ok([["docs/all.md"]]), Ok([["docs/all.md"]]), Ok([["bundle.concat"]]), Err("attribute 'out' must be a string")]

expect
	match rule(Rule.with_attrs(bundle, [("out", String("a \"\$(b)`c`.md"))])) {
		Ok({ actions: [{ argv: ["/bin/sh", "-c", script, "--", out, ..], outputs: [declared], .. }], .. }) =>
			(out == "docs/a \"\$(b)`c`.md") and (declared == out) and !script.contains("docs/")
		_ => Bool.False
	}
