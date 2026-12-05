app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Action exposing [Step]
import pf.Cmd
import pf.Attr
import pf.Bun
import pf.Npm
import pf.Target

declared_providers = ["DefaultInfo", "NpmPackageInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	package_name = Attr.required_string(input, "package_name")?
	policy_label =
		match Attr.string(input, "policy") {
			Ok(label) => Ok(qualify_label(input, label))
			Err(_) => Err("missing required attribute 'policy': the label of this workspace's npm policy module, also listed in deps")
		}?
	policy_dep =
		match input.deps.find_first(|d| d.label == policy_label) {
			Ok(dep) => Ok(dep)
			Err(_) => Err("deps must include ${policy_label} (the npm policy named by 'policy')")
		}?
	policy =
		match Target.input_exec_paths({ ..input, srcs: [], deps: [policy_dep] }) {
			[path] => Ok(path)
			paths => Err("${policy_label} must provide exactly one file (the npm policy module), found ${paths.len().to_str()}")
		}?
	pack_deps = { ..input, deps: input.deps.drop_if(|d| d.label == policy_label) }
	dist = if (input.pkg.is_empty()) "dist" else "dist/${input.pkg}"
	tarball = "${dist}/${archive_name(package_name)}"
	pack =
		Action.new(0)
			.steps(Bun.action_prelude(Bool.True))
			.steps(pack_steps(Target.workspace_path(input, "."), package_name, tarball))
			.toolchains(Bun.toolchains.append(Bun.package_store))
			.build()
	check =
		Action.new(1)
			.steps([Scratch(["HOME"]), Run(Cmd.new("bun").args([ToolchainPath("rule_scripts", "npm-package-checks.ts"), Opt("--policy", In(policy))]).input(tarball).arg(package_name))])
			.toolchains(Bun.toolchains.append("rule_scripts"))
			.build()
	Ok({
		depsets: [
			Target.inputs_depset(pack_deps),
			{ direct: [], generated: [tarball], transitive: Target.dep_files({ ..input, deps: [policy_dep] }) },
			{ direct: [], generated: [tarball], transitive: [] },
		],
		actions: [pack, check],
		run_spec: Some({
			entrypoint: Action.render(run_steps(tarball), Workspace),
			pass_through_env: Bun.pass_through_env,
			input_depset: 2,
			toolchains: [],
			exec: Any,
		}),
		providers: [Target.default_info(2), Npm.provider({ tarball, package_name, policy })],
		externals: [],
	})
}

qualify_label : Input, Str -> Str
qualify_label = |input, label| if (label.starts_with(":")) "//${input.pkg}${label}" else label

archive_name : Str -> Str
archive_name = |package_name| "${package_name.drop_prefix("@").replace_each("/", "-")}.tgz"

pack_steps : Str, Str, Str -> List(Step)
pack_steps = |pkg_dir, package_name, tarball| [
	Run(Cmd.new("bun").arg("run").opt("--filter", "${package_name}...").arg("build")),
	Script(
		[
			"find \"\$PKG_DIR\" -name node_modules -prune -o -type f ! -perm -u+w -print | while IFS= read -r f; do",
			"  cp \"\$f\" \"\$f.sindri-w\" && chmod u+w \"\$f.sindri-w\" && mv -f \"\$f.sindri-w\" \"\$f\"",
			"done",
		],
		[("PKG_DIR", In(pkg_dir))],
	),
	Scratch(["NPM_PACK"]),
	Run(Cmd.new("bun").arg("pm").arg("pack").args([Opt("--destination", Env("NPM_PACK"))]).in_dir(pkg_dir)),
	MkdirParent(Out(tarball)),
	OnlyFile("\$NPM_PACK", ".tgz", Out(tarball)),
]

run_steps : Str -> List(Step)
run_steps = |tarball| [
	Script(["if [ \"\$#\" -ne 0 ]; then echo \"npm_package takes no arguments after --\" >&2; exit 2; fi"], []),
	CopyToWorkspace([tarball]),
	Run(Cmd.new("echo").arg("npm archive: ${tarball}")),
]

files_dep = |label, id| { label, providers: [Target.default_info(id)] }

result_pkg = {
	..Rule.blank_input,
	pkg: "libs/ts/result",
	name: "package",
	src_artifact_ids: [3],
	deps: [files_dep("//:bun-workspace", 1), files_dep("//libs/ts/result:result", 2), files_dep(policy_label, 9)],
	attrs: [{ key: "package_name", value: String("@mimiskelda/result") }, { key: "policy", value: String(policy_label) }],
	depset_files: [{ key: 9, value: [policy_file] }],
}

policy_label = "//:npm-package-policy"

policy_file = "policy/npm.ts"

archive = "dist/libs/ts/result/mimiskelda-result.tgz"

expect {
	pack_script = Str.join_with(
		[
			"set -eu",
			"export TMPDIR=/tmp HOME=\"\$PWD/.sindri-home\"",
			"mkdir -p \"\$HOME\"",
			"for sindri_f in 'package.json' 'bun.lock' 'bunfig.toml'; do",
			"  [ -f \"\$sindri_f\" ] || { printf 'missing input %s: %s\\n' \"\$sindri_f\" 'add //:bun-workspace to this target'\\''s deps' >&2; exit 1; }",
			"done",
			"BUN_CACHE=\"\$PWD/.sindri-bun-cache\"",
			"mkdir -p \"\$BUN_CACHE\"",
			"link_packages() { [ -e \"\$1\" ] || return 0; ln -s \"\$@\" \"\$BUN_CACHE/\"; }",
			"link_packages \"\$(cd \"\$SINDRI_TOOLCHAIN_BUN_PACKAGES\" && pwd)\"/*",
			"bun install --frozen-lockfile --offline --cache-dir \"\$BUN_CACHE\"",
			"'bun' 'run' '--filter' '@mimiskelda/result...' 'build'",
			"PKG_DIR='libs/ts/result'",
			"find \"\$PKG_DIR\" -name node_modules -prune -o -type f ! -perm -u+w -print | while IFS= read -r f; do",
			"  cp \"\$f\" \"\$f.sindri-w\" && chmod u+w \"\$f.sindri-w\" && mv -f \"\$f.sindri-w\" \"\$f\"",
			"done",
			"export TMPDIR=/tmp NPM_PACK=\"\$PWD/.sindri-npm-pack\"",
			"mkdir -p \"\$NPM_PACK\"",
			"(cd 'libs/ts/result' && 'bun' 'pm' 'pack' '--destination' \"\$NPM_PACK\")",
			"mkdir -p \"\$(dirname '${archive}')\"",
			"sindri_only=",
			"for sindri_f in \"\$NPM_PACK\"/*'.tgz'; do",
			"  [ -f \"\$sindri_f\" ] || continue",
			"  [ -z \"\$sindri_only\" ] || { printf 'more than one %s file in %s\\n' '.tgz' \"\$NPM_PACK\" >&2; exit 1; }",
			"  sindri_only=\"\$sindri_f\"",
			"done",
			"[ -n \"\$sindri_only\" ] || { printf 'no %s file in %s\\n' '.tgz' \"\$NPM_PACK\" >&2; exit 1; }",
			"cp \"\$sindri_only\" '${archive}'",
		],
		"\n",
	)
	check_script = "set -eu\ncase \"\$SINDRI_TOOLCHAIN_RULE_SCRIPTS\" in /*) ;; *) SINDRI_TOOLCHAIN_RULE_SCRIPTS=\"\$PWD/\$SINDRI_TOOLCHAIN_RULE_SCRIPTS\" ;; esac\nexport TMPDIR=/tmp HOME=\"\$PWD/.sindri-home\"\nmkdir -p \"\$HOME\"\nexec 'bun' \"\$SINDRI_TOOLCHAIN_RULE_SCRIPTS\"'/npm-package-checks.ts' '--policy' '${policy_file}' '${archive}' '@mimiskelda/result'"
	match rule(result_pkg) {
		Ok({ depsets, actions: [pack, check], run_spec: Some(spec), providers, .. }) =>
			(depsets == [{ direct: [3], generated: [], transitive: [1, 2] }, { direct: [], generated: [archive], transitive: [9] }, { direct: [], generated: [archive], transitive: [] }])
				and (pack.argv == ["/bin/sh", "-c", pack_script, "--"])
				and (pack.outputs == [archive])
				and (pack.input_depset == 0)
				and (pack.env == [{ key: "PATH", value: "/usr/bin:/bin" }])
				and (pack.toolchains == ["bun", "bun_packages"])
				and (check.argv == ["/bin/sh", "-c", check_script, "--"])
				and (check.outputs == [])
				and (check.input_depset == 1)
				and (check.toolchains == ["bun", "rule_scripts"])
				and (spec.input_depset == 2)
				and (spec.toolchains == [])
				and (providers == [Target.default_info(2), Npm.provider({ tarball: archive, package_name: "@mimiskelda/result", policy: policy_file })])
		_ => Bool.False
	}
}

expect {
	run_script = Str.join_with(
		[
			"set -eu",
			"SINDRI_OUTPUTS=\"\$PWD\"",
			"cd \"\$SINDRI_WORKSPACE_ROOT\"",
			"if [ \"\$#\" -ne 0 ]; then echo \"npm_package takes no arguments after --\" >&2; exit 2; fi",
			"mkdir -p \"\$(dirname '${archive}')\"",
			"rm -f '${archive}'",
			"cp \"\$SINDRI_OUTPUTS\"/'${archive}' '${archive}'",
			"'echo' 'npm archive: ${archive}'",
		],
		"\n",
	)
	Rule.run_spec_of(rule(result_pkg)).map_ok(|s| s.entrypoint) == Ok(["/bin/sh", "-c", run_script, "--"])
}

expect rule({ ..result_pkg, attrs: [] }) == Err("missing required string attribute 'package_name'")

expect
	(rule({ ..result_pkg, deps: result_pkg.deps.drop_last(1) }) == Err("deps must include //:npm-package-policy (the npm policy named by 'policy')"))
		and (rule({ ..result_pkg, attrs: result_pkg.attrs.drop_last(1) }) == Err("missing required attribute 'policy': the label of this workspace's npm policy module, also listed in deps"))
		and (rule({ ..result_pkg, depset_files: [{ key: 9, value: [policy_file, "policy/other.ts"] }] }) == Err("//:npm-package-policy must provide exactly one file (the npm policy module), found 2"))

expect {
	local = { ..result_pkg, deps: result_pkg.deps.drop_last(1).append(files_dep("//libs/ts/result:policy", 9)), attrs: [{ key: "package_name", value: String("@mimiskelda/result") }, { key: "policy", value: String(":policy") }] }
	rule(local).is_ok()
}
