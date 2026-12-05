app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Rule exposing [Input, Output]
import pf.Release
import pf.Target

declared_providers = ["DefaultInfo", "PublishInfo", "ReleaseAssetInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	info = Release.from_deps(input)?
	if input.deps.len() != 1 or input.deps.any(|dep| dep.providers.any(|p| p.name == "PublishInfo")) {
		Err("deps must be exactly one release_asset target: other deps would run before the upload")
	} else {
		Ok(
			Target.run_target(
				input,
				{
					entrypoint: ["/bin/sh", "-c", script, "--", input.label, info.path, info.version_file],
					pass_through_env: ["PATH", "HOME", "TMPDIR", "GH_TOKEN", "GITHUB_TOKEN", "GH_REPO", "GH_HOST"],
					externals: [],
					toolchains: [],
				},
			)
				|> Target.with_marker("PublishInfo")
				|> Release.add_provider(info),
		)
	}
}

script : Str
script =
	Str.join_with(
		[
			"set -eu",
			"cd \"\$SINDRI_WORKSPACE_ROOT\"",
			"LABEL=\$1 ASSET=\$2 VERSION_FILE=\$3",
			"shift 3",
			"fail() { printf '%s: %s\\n' \"\$LABEL\" \"\$1\" >&2; exit 1; }",
			"TAG= VERSION= CLOBBER= DRY_RUN=\${SINDRI_DRY_RUN:-}",
			"while [ \$# -gt 0 ]; do",
			"  case \"\$1\" in",
			"    --tag|--version) [ \$# -ge 2 ] || fail \"\$1 needs a value\"; if [ \"\$1\" = --tag ]; then TAG=\$2; else VERSION=\$2; fi; shift 2 ;;",
			"    --clobber) CLOBBER=--clobber; shift ;;",
			"    --dry-run) DRY_RUN=1; shift ;;",
			"    *) fail \"unknown argument '\$1' (expected --tag, --version, --clobber or --dry-run)\" ;;",
			"  esac",
			"done",
			"[ -n \"\$TAG\" ] || fail \"--tag is required: the release to upload to\"",
			"case \"\$TAG\" in -*|.*|*[!A-Za-z0-9._+-]*) fail \"unsafe release tag '\$TAG'\" ;; esac",
			"if [ -n \"\$VERSION\" ]; then",
			"  case \"\$VERSION\" in [0-9]*.[0-9]*.[0-9]*) ;; *) fail \"--version '\$VERSION' is not a semantic version\" ;; esac",
			"  case \"\$VERSION\" in *[!A-Za-z0-9.+-]*) fail \"--version '\$VERSION' is not a semantic version\" ;; esac",
			"  case \"\$TAG\" in *\"-v\$VERSION\") ;; *) fail \"release tag \$TAG does not match version \$VERSION\" ;; esac",
			"fi",
			"if [ -n \"\$VERSION_FILE\" ]; then",
			"  [ -s \"\$VERSION_FILE\" ] || fail \"\$VERSION_FILE is missing or empty\"",
			"  ASSET_VERSION=\$(cat \"\$VERSION_FILE\")",
			"  [ -n \"\$VERSION\" ] || fail \"--version is required: \$ASSET is version \$ASSET_VERSION\"",
			"  [ \"\$VERSION\" = \"\$ASSET_VERSION\" ] || fail \"\$ASSET is version \$ASSET_VERSION, not \$VERSION; refusing to upload an ambiguous version\"",
			"fi",
			"NAME=\${ASSET##*/}",
			"[ -f \"\$ASSET\" ] && [ -s \"\$ASSET\" ] || fail \"\$ASSET is missing or empty\"",
			"[ -f \"\$ASSET.sha256\" ] || fail \"\$ASSET.sha256 is missing\"",
			"read -r WANT FILE <\"\$ASSET.sha256\" || fail \"\$ASSET.sha256 is empty\"",
			"[ \"\$FILE\" = \"\$NAME\" ] || fail \"\$ASSET.sha256 names '\$FILE', not \$NAME\"",
			"if command -v sha256sum >/dev/null 2>&1; then SUM=\$(sha256sum \"\$ASSET\"); else SUM=\$(shasum -a 256 \"\$ASSET\"); fi",
			"SUM=\${SUM%% *}",
			"[ \"\$SUM\" = \"\$WANT\" ] || fail \"\$ASSET has sha256 \$SUM, but \$ASSET.sha256 says \$WANT\"",
			"if [ \"\$DRY_RUN\" = 1 ]; then",
			"  printf '%s: dry run: would upload %s and %s.sha256 (sha256 %s) to release %s\\n' \"\$LABEL\" \"\$ASSET\" \"\$ASSET\" \"\$SUM\" \"\$TAG\"",
			"  exit 0",
			"fi",
			"command -v gh >/dev/null 2>&1 || fail \"gh is not on PATH\"",
			"gh release view \"\$TAG\" --json tagName >/dev/null || fail \"release \$TAG does not exist; create it before uploading\"",
			"gh release upload \"\$TAG\" \"\$ASSET\" \"\$ASSET.sha256\" \${CLOBBER:+\"\$CLOBBER\"}",
			"LISTED=\$(gh release view \"\$TAG\" --json assets --jq '.assets[].name')",
			"for N in \"\$NAME\" \"\$NAME.sha256\"; do",
			"  printf '%s\\n' \"\$LISTED\" | grep -Fxq -- \"\$N\" || fail \"\$N is not on release \$TAG after the upload\"",
			"done",
			"printf '%s: uploaded %s and %s.sha256 (sha256 %s) to release %s\\n' \"\$LABEL\" \"\$NAME\" \"\$NAME\" \"\$SUM\" \"\$TAG\"",
		],
		"\n",
	)

staged = { path: "dist/release-assets/regent-linux-x64", version_file: "dist/release-assets/regent-linux-x64.version" }

upload = {
	..Rule.blank_input,
	label: "//apps/regent:release-upload",
	pkg: "apps/regent",
	deps: [{ label: "//apps/regent:release-asset", providers: [Target.default_info(4), Release.provider(staged)] }],
}

expect
	match rule(upload) {
		Ok({ depsets: [inputs], actions: [], run_spec: Some(spec), providers, .. }) =>
			(inputs == { direct: [], generated: [], transitive: [4] })
				and (spec.entrypoint == ["/bin/sh", "-c", script, "--", "//apps/regent:release-upload", staged.path, staged.version_file])
				and (spec.pass_through_env.contains("GH_TOKEN"))
				and (spec.toolchains == [])
				and (providers.contains(Release.provider(staged)))
		_ => Bool.False
	}

expect
	match Rule.run_spec_of(rule(upload)) {
		Ok({ entrypoint: ["/bin/sh", "-c", s, ..], .. }) =>
			!s.contains("release create") and !s.contains("release edit") and !s.contains("release delete")
		_ => Bool.False
	}

expect rule({ ..upload, deps: [] }) == Err("deps must include a release_asset target (it provides ReleaseAssetInfo)")

expect {
	extra = { label: "//apps/regent:deploy", providers: [Target.default_info(5), { name: "PublishInfo", fields: [] }] }
	chained = { label: "//apps/regent:other-upload", providers: [Target.default_info(5), { name: "PublishInfo", fields: [] }, Release.provider(staged)] }
	refused = Err("deps must be exactly one release_asset target: other deps would run before the upload")
	(rule({ ..upload, deps: upload.deps.append(extra) }) == refused) and (rule({ ..upload, deps: [chained] }) == refused)
}
