app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Buf
import pf.Bun
import pf.Target

declared_providers = ["DefaultInfo", "FixInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	Attr.check_moved(input, "buf_generate_check")?
	generator = Buf.generator(input)?
	Ok(Target.as_fix(Bun.run_target_with_toolchains(input, { steps: [Run(generator.rest())], extra_env: [] }, Buf.toolchains.concat(Buf.generator_toolchains(generator)))))
}

with_attrs = |attrs| Rule.with_attrs(Rule.blank_input, attrs)

layout = [("scope", String("acme")), ("header", String("Made by //schema:generate. DO NOT EDIT.")), ("gen_root", String("out/gen"))]

expect
	[
		with_attrs(layout),
		with_attrs([("generator", Array([String("tools/gen.ts")]))]),
		with_attrs([("generator", String("tools/gen.ts")), ("gen_root", String("gen"))]),
		with_attrs([]),
		with_attrs(layout.drop_last(1)),
		with_attrs(layout.drop_last(1).append(("gen_root", String("../gen")))),
		with_attrs(layout.drop_last(1).append(("gen_root", String("/gen")))),
		with_attrs([("check", Bool(Bool.True))]),
	].map(|input| Bun.commands_of(rule(input)))
		== [
			Ok((Err(NoAction), ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' \"\$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/buf-generate.ts' '--scope' 'acme' '--header' 'Made by //schema:generate. DO NOT EDIT.' '--gen-root' 'out/gen' \"\$@\"", "--"])),
			Ok((Err(NoAction), ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'tools/gen.ts' \"\$@\"", "--"])),
			Ok((Err(NoAction), ["/bin/sh", "-c", "set -eu\ncd \"\$SINDRI_WORKSPACE_ROOT\"\n'bun' 'install' '--frozen-lockfile' >&2\nexec 'bun' 'tools/gen.ts' '--gen-root' 'gen' \"\$@\"", "--"])),
			Err("missing required string attribute 'scope'"),
			Err("missing required string attribute 'gen_root'"),
			Err("attribute 'gen_root' must be a workspace-relative directory such as \"gen\", without '.' or '..' segments: ../gen"),
			Err("attribute 'gen_root' must be a workspace-relative directory such as \"gen\", without '.' or '..' segments: /gen"),
			Err("attribute 'check' is gone: use the `buf_generate_check` rule for the check"),
		]

expect
	match (rule(with_attrs(layout)), rule(with_attrs([("generator", String("g.ts"))]))) {
		(Ok({ actions: [], run_spec: Some({ toolchains: ["bun", "buf", "rule_scripts"], .. }), providers: [_, { name: "FixInfo", .. }], .. }), Ok({ run_spec: Some({ toolchains: ["bun", "buf"], .. }), .. })) => Bool.True
		_ => Bool.False
	}
