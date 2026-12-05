app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action exposing [Step]
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Buf
import pf.Target

declared_providers = ["DefaultInfo", "CheckInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	steps = breaking_steps(input)?
	Ok(
		Target.as_check(
			Target.run_target(
				input,
				{
					entrypoint: Action.render(steps, Workspace),
					pass_through_env: Buf.pass_through_env.concat(["GITHUB_BASE_REF"]),
					externals: [],
					toolchains: Buf.toolchains,
				},
			),
		),
	)
}

breaking_steps : Input -> Try(List(Step), Str)
breaking_steps = |input| {
	paths = Attr.optional_string_list(input, "paths")?
	Ok([Script(script_lines, [("MODULE", Lit(input.pkg)), ("PATHS", Lit(Str.join_with(paths, " ")))])])
}

script_lines : List(Str)
script_lines = [
	"AGAINST=\"origin/\${GITHUB_BASE_REF:-main}\"",
	"while [ \"\$#\" -gt 0 ]; do",
	"  case \"\$1\" in",
	"    --against) [ \"\$#\" -ge 2 ] || { echo \"buf_breaking: --against needs a Git ref\" >&2; exit 2; }; AGAINST=\"\$2\"; shift 2 ;;",
	"    --against=*) AGAINST=\"\${1#--against=}\"; shift ;;",
	"    *) echo \"buf_breaking: unknown argument \$1 (expected --against <ref>)\" >&2; exit 2 ;;",
	"  esac",
	"done",
	"if ! git rev-parse --verify --quiet \"\$AGAINST^{commit}\" >/dev/null; then",
	"  echo \"buf_breaking: unknown Git ref \$AGAINST; fetch it first (for example \\`git fetch --depth=1 origin main\\`)\" >&2",
	"  exit 1",
	"fi",
	"BASE=\"\$(git merge-base HEAD \"\$AGAINST\" 2>/dev/null || git rev-parse \"\$AGAINST^{commit}\")\"",
	"if ! git ls-tree -r --name-only \"\$BASE\" -- \"\$MODULE\" | grep -q '\\.proto\$'; then",
	"  AT=\"\$AGAINST\"",
	"  [ \"\$BASE\" = \"\$(git rev-parse \"\$AGAINST^{commit}\")\" ] || AT=\"the merge-base of HEAD and \$AGAINST\"",
	"  echo \"\$MODULE/ has no .proto files at \$AT; nothing to compare, skipping buf breaking.\"",
	"  exit 0",
	"fi",
	"BASELINE=\"\$(mktemp -d)\"",
	"trap 'rm -rf \"\$BASELINE\"' EXIT",
	"ARCHIVED=\"\"",
	"for p in buf.yaml \"\$MODULE\"; do",
	"  if git cat-file -e \"\$BASE:\$p\" 2>/dev/null; then ARCHIVED=\"\$ARCHIVED \$p\"; fi",
	"done",
	"git archive --format=tar \"\$BASE\" -- \$ARCHIVED | tar -x -C \"\$BASELINE\"",
	"buf build --output \"\$BASELINE/current.binpb\"",
	"(cd \"\$BASELINE\" && buf build --output previous.binpb)",
	"set --",
	"for p in \$PATHS; do set -- \"\$@\" --path \"\$p\"; done",
	"buf breaking \"\$BASELINE/current.binpb\" --against \"\$BASELINE/previous.binpb\" \"\$@\"",
]

expect
	[Rule.blank_input, Rule.with_attrs(Rule.blank_input, [("paths", Array([String("acme"), String("shop")]))])]
		.map(|input| Rule.run_spec_of(rule({ ..input, pkg: "proto" })).map_ok(|s| (s.entrypoint, s.toolchains, s.pass_through_env.contains("GITHUB_BASE_REF"))))
		== [
			Ok((["/bin/sh", "-c", Str.join_with(["set -eu", "cd \"\$SINDRI_WORKSPACE_ROOT\"", "MODULE='proto'", "PATHS=''"].concat(script_lines), "\n"), "--"], ["buf"], Bool.True)),
			Ok((["/bin/sh", "-c", Str.join_with(["set -eu", "cd \"\$SINDRI_WORKSPACE_ROOT\"", "MODULE='proto'", "PATHS='acme shop'"].concat(script_lines), "\n"), "--"], ["buf"], Bool.True)),
		]

expect
	rule({ ..Rule.blank_input, pkg: "proto" }).map_ok(|out| out.providers.map(|p| p.name)) == Ok(["DefaultInfo", "CheckInfo"])
