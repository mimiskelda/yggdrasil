app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Bun
import pf.Npm
import pf.Target

declared_providers = ["DefaultInfo", "NpmPackageInfo", "PublishInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	info = Npm.from_deps(input)?
	inputs = Target.inputs_depset(input)
	Ok(
		{
			..Target.run_target(
				input,
				{
					entrypoint: ["/bin/sh", "-c", Str.join_with(script, "\n"), "--", info.tarball, info.package_name, info.policy],
					pass_through_env: Bun.pass_through_env.concat(["GITHUB_REPOSITORY", "GH_TOKEN", "GITHUB_TOKEN", "NODE_AUTH_TOKEN", "NPM_PUBLISH_LOCK_DIR"]),
					externals: [],
					toolchains: Bun.toolchains.append("rule_scripts"),
				},
			),
			depsets: [{ ..inputs, transitive: inputs.transitive.append(info.publish_files) }],
		}
			|> Target.with_marker("PublishInfo")
			|> Npm.add_provider({ ..info, publish_files: 0 }),
	)
}

script : List(Str)
script = [
	"set -eu",
	"TARBALL=\"\$PWD/\$1\"",
	"PKG_NAME=\"\$2\"",
	"POLICY=\"\$PWD/\$3\"",
	"shift 3",
	"if [ \"\${SINDRI_DRY_RUN:-}\" = 1 ]; then set -- \"\$@\" --dry-run; fi",
	"STAGE=\"\$(mktemp -d)\"",
	"trap 'rm -rf \"\$STAGE\"' EXIT",
	"cp \"\$TARBALL\" \"\$STAGE/\"",
	"(cd \"\$STAGE\" && exec bun \"\$SINDRI_TOOLCHAIN_RULE_SCRIPTS/npm-publish.ts\" --policy \"\$POLICY\" --name \"\$PKG_NAME\" \"\$@\")",
]

archive = "dist/apps/regent/mimiskelda-regent-cli.tgz"

regent = {
	..Rule.blank_input,
	pkg: "apps/regent",
	deps: [{ label: "//apps/regent:package", providers: [Target.default_info(4), Npm.provider({ tarball: archive, package_name: "@mimiskelda/regent-cli", policy: "policy/npm.ts", publish_files: 5 })] }],
}

expect
	match rule(regent) {
		Ok({ depsets: [inputs], actions: [], run_spec: Some(spec), providers, .. }) =>
			(inputs == { direct: [], generated: [], transitive: [4, 5] })
				and (providers.contains(Npm.provider({ tarball: archive, package_name: "@mimiskelda/regent-cli", policy: "policy/npm.ts", publish_files: 0 })))
				and (spec.entrypoint.drop_first(3) == ["--", archive, "@mimiskelda/regent-cli", "policy/npm.ts"])
				and (spec.pass_through_env.contains("NODE_AUTH_TOKEN"))
				and (spec.toolchains == ["bun", "rule_scripts"])
		_ => Bool.False
	}

expect
	match Rule.run_spec_of(rule(regent)) {
		Ok({ entrypoint: ["/bin/sh", "-c", s, ..], .. }) =>
			!s.contains("bun install") and !s.contains("build") and !s.contains("pm pack") and !s.contains("release-please")
		_ => Bool.False
	}

expect rule({ ..regent, deps: [] }) == Err("deps must include an npm_package target (it provides NpmPackageInfo)")
