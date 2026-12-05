app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action exposing [Step]
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Exec
import pf.Release
import pf.Target

declared_providers = ["DefaultInfo", "ExecutableInfo", "ReleaseAssetInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	exec = Exec.from_deps(input)?
	name = safe_word(input, "asset_name")?
	os = Attr.required_string(input, "os")?
	if !["linux", "darwin"].contains(os) {
		Err("attribute 'os' must be 'linux' or 'darwin', got '${os}'")
	} else {
		arch = Attr.required_string(input, "arch")?
		(elf_machine, macho_cputype) = arch_codes(arch)?
		out_dir = Attr.string_or(input, "out_dir", "dist/release-assets")
		if out_dir.is_empty() or out_dir.starts_with("/") or out_dir.split_on("/").contains("..") {
			Err("attribute 'out_dir' must be a workspace-relative path without '..'")
		} else {
			asset = "${name}-${os}-${arch}"
			version = version_from(input)?
			version_file = if (version == NoVersion) "" else "${out_dir}/${asset}.version"
			toolchains = if (version == NoVersion) [] else ["bun"]
			steps = asset_steps({ label: input.label, bin: exec.path, out_dir, asset, os, arch, elf_machine, macho_cputype, version })
			Exec.run_step(input, exec, { steps, pass_through_env: ["PATH"], toolchains })
				|> Release.add_provider({ path: "${out_dir}/${asset}", version_file })
				|> Ok
		}
	}
}

Version : [NoVersion, FromJson(Str, Str)]

asset_steps : { label : Str, bin : Str, out_dir : Str, asset : Str, os : Str, arch : Str, elf_machine : Str, macho_cputype : Str, version : Version } -> List(Step)
asset_steps = |a| {
	vars = [
		("LABEL", Lit(a.label)),
		("BIN", In(a.bin)),
		("OUT", Lit(a.out_dir)),
		("ASSET", Lit(a.asset)),
		("OS", Lit(a.os)),
		("ARCH", Lit(a.arch)),
		("ELF_WANT", Lit(a.elf_machine)),
		("MACHO_WANT", Lit(a.macho_cputype)),
	]
	version =
		match a.version {
			NoVersion => []
			FromJson(file, field) => [Script(version_lines, [("VERSION_JSON", In(file)), ("VERSION_FIELD", Lit(field))])]
		}
	[Script(check_lines, vars)].concat(version).append(Script(stage_lines, []))
}

version_from : Input -> Try(Version, Str)
version_from = |input|
	match Attr.get(input, "version_from") {
		Err(Absent) => Ok(NoVersion)
		Ok(_) =>
			match Attr.string_list(input, "version_from") {
				Ok([file]) if !file.is_empty() => Ok(FromJson(Target.qualify(input, file), "version"))
				Ok([file, field]) if !file.is_empty() and !field.is_empty() => Ok(FromJson(Target.qualify(input, file), field))
				_ => Err("attribute 'version_from' must be a JSON file, optionally followed by a field name")
			}
	}

arch_codes : Str -> Try((Str, Str), Str)
arch_codes = |arch|
	match arch {
		"x64" => Ok(("003e", "01000007"))
		"arm64" => Ok(("00b7", "0100000c"))
		_ => Err("attribute 'arch' must be 'x64' or 'arm64', got '${arch}'")
	}

safe_word : Input, Str -> Try(Str, Str)
safe_word = |input, key| {
	value = Attr.required_string(input, key)?
	ok = |b| (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '.' or b == '_' or b == '-'
	bytes = value.to_utf8()
	if bytes.is_empty() or !bytes.all(ok) or value.starts_with(".") {
		Err("attribute '${key}' must be letters, digits, '.', '_' or '-', got '${value}'")
	} else {
		Ok(value)
	}
}

check_lines : List(Str)
check_lines = [
	"fail() { printf '%s: %s\\n' \"\$LABEL\" \"\$1\" >&2; exit 1; }",
	"[ -f \"\$BIN\" ] && [ -s \"\$BIN\" ] || fail \"\$BIN is missing or empty\"",
	"[ -x \"\$BIN\" ] || fail \"\$BIN is not executable\"",
	"hex() { od -An -v -j \"\$1\" -N \"\$2\" -tx1 \"\$BIN\" | tr -d ' \\n'; }",
	"swap() { printf '%s' \"\$1\" | sed 's/../& /g' | awk '{ for (i = NF; i > 0; i--) printf \"%s\", \$i }'; }",
	"word() { W=\$(hex \"\$1\" \"\$2\"); [ \"\${#W}\" -eq \$((\$2 * 2)) ] || fail \"\$BIN is truncated\"; if [ \"\$3\" = le ]; then swap \"\$W\"; else printf '%s' \"\$W\"; fi; }",
	"MAGIC=\$(hex 0 4)",
	"case \"\$OS:\$MAGIC\" in",
	"  linux:7f454c46)",
	"    case \"\$(hex 5 1)\" in 01) ORDER=le ;; 02) ORDER=be ;; *) fail \"\$BIN has an unknown ELF byte order\" ;; esac",
	"    MACHINE=\$(word 18 2 \$ORDER)",
	"    [ \"\$MACHINE\" = \"\$ELF_WANT\" ] || fail \"\$BIN is an ELF executable for machine 0x\$MACHINE, not \$ARCH (0x\$ELF_WANT)\" ;;",
	"  darwin:cffaedfe|darwin:feedfacf)",
	"    if [ \"\$MAGIC\" = cffaedfe ]; then ORDER=le; else ORDER=be; fi",
	"    CPU=\$(word 4 4 \$ORDER)",
	"    [ \"\$CPU\" = \"\$MACHO_WANT\" ] || fail \"\$BIN is a Mach-O executable for cputype 0x\$CPU, not \$ARCH (0x\$MACHO_WANT)\" ;;",
	"  darwin:cafebabe|darwin:bebafeca)",
	"    if [ \"\$MAGIC\" = bebafeca ]; then ORDER=le; else ORDER=be; fi",
	"    N=\$((0x\$(word 4 4 \$ORDER)))",
	"    [ \"\$N\" -ge 1 ] && [ \"\$N\" -le 64 ] || fail \"\$BIN is a universal binary with \$N slices\"",
	"    I=0 FOUND= SLICES=",
	"    while [ \"\$I\" -lt \"\$N\" ]; do",
	"      CPU=\$(word \$((8 + 20 * I)) 4 \$ORDER)",
	"      SLICES=\"\$SLICES 0x\$CPU\"",
	"      if [ \"\$CPU\" = \"\$MACHO_WANT\" ]; then FOUND=1; fi",
	"      I=\$((I + 1))",
	"    done",
	"    [ -n \"\$FOUND\" ] || fail \"\$BIN is a universal binary without an \$ARCH slice (0x\$MACHO_WANT; it has\$SLICES)\" ;;",
	"  *) fail \"\$BIN is not a \$OS executable (magic \$MAGIC)\" ;;",
	"esac",
	"VERSION= VERSIONED=",
]

version_lines : List(Str)
version_lines = [
	"VERSION=\$(bun -e 'const [f, k] = process.argv.slice(-2); const v = JSON.parse(require(\"fs\").readFileSync(f, \"utf8\"))[k]; if (typeof v !== \"string\" || !v) process.exit(1); process.stdout.write(v);' \"\$VERSION_JSON\" \"\$VERSION_FIELD\") || fail \"cannot read string field '\$VERSION_FIELD' from \$VERSION_JSON\"",
	"VERSIONED=1",
]

stage_lines : List(Str)
stage_lines = [
	"mkdir -p \"\$OUT\"",
	"rm -f \"\$OUT/\$ASSET\" \"\$OUT/\$ASSET.sha256\" \"\$OUT/\$ASSET.version\"",
	"cp \"\$BIN\" \"\$OUT/\$ASSET\"",
	"chmod 755 \"\$OUT/\$ASSET\"",
	"cd \"\$OUT\"",
	"if command -v sha256sum >/dev/null 2>&1; then SUM=\$(sha256sum \"\$ASSET\"); else SUM=\$(shasum -a 256 \"\$ASSET\"); fi",
	"SUM=\${SUM%% *}",
	"printf '%s  %s\\n' \"\$SUM\" \"\$ASSET\" >\"\$ASSET.sha256\"",
	"if [ -n \"\$VERSIONED\" ]; then printf '%s\\n' \"\$VERSION\" >\"\$ASSET.version\"; fi",
	"printf '%s: %s/%s sha256 %s%s\\n' \"\$LABEL\" \"\$OUT\" \"\$ASSET\" \"\$SUM\" \"\${VERSION:+ version \$VERSION}\"",
]

asset = |attrs|
	Rule.with_attrs(
		{
			..Rule.blank_input,
			label: "//apps/regent:release-asset",
			pkg: "apps/regent",
			deps: [{ label: "//apps/regent:smoke", providers: [Exec.provider({ path: "dist/regent" })] }],
		},
		attrs,
	)

step_of : Input -> Try((List(Str), List(Str), Release.AssetInfo), Str)
step_of = |input|
	match rule(input) {
		Ok({ run_spec: Some({ entrypoint, pass_through_env: ["PATH"], toolchains, .. }), providers, .. }) =>
			match Release.from_deps({ ..Rule.blank_input, deps: [{ label: "//x:y", providers }] }) {
				Ok(info) if providers.contains(Exec.provider({ path: "dist/regent" })) => Ok((entrypoint, toolchains, info))
				_ => Err("unexpected providers")
			}
		Ok(_) => Err("unexpected run spec")
		Err(msg) => Err(msg)
	}

rendered : List(Str), List(Str) -> List(Str)
rendered = |asset_vars, version_vars| {
	version = if (version_vars.is_empty()) [] else version_vars.concat(version_lines)
	lines = ["set -eu", "cd \"\$SINDRI_WORKSPACE_ROOT\"", "LABEL='//apps/regent:release-asset'", "BIN='dist/regent'"].concat(asset_vars).concat(check_lines).concat(version).concat(stage_lines)
	["/bin/sh", "-c", Str.join_with(lines, "\n"), "--"]
}

attrs_for = |os, arch| [("asset_name", String("regent")), ("os", String(os)), ("arch", String(arch))]

unversioned = |path| { path, version_file: "" }

expect
	[
		asset(attrs_for("darwin", "arm64")),
		asset(attrs_for("linux", "x64").append(("out_dir", String("out/my assets")))),
		asset([("asset_name", String("regent-cli_1.x")), ("os", String("linux")), ("arch", String("arm64"))]),
	].map(step_of)
		== [
			Ok((rendered(["OUT='dist/release-assets'", "ASSET='regent-darwin-arm64'", "OS='darwin'", "ARCH='arm64'", "ELF_WANT='00b7'", "MACHO_WANT='0100000c'"], []), [], unversioned("dist/release-assets/regent-darwin-arm64"))),
			Ok((rendered(["OUT='out/my assets'", "ASSET='regent-linux-x64'", "OS='linux'", "ARCH='x64'", "ELF_WANT='003e'", "MACHO_WANT='01000007'"], []), [], unversioned("out/my assets/regent-linux-x64"))),
			Ok((rendered(["OUT='dist/release-assets'", "ASSET='regent-cli_1.x-linux-arm64'", "OS='linux'", "ARCH='arm64'", "ELF_WANT='00b7'", "MACHO_WANT='0100000c'"], []), [], unversioned("dist/release-assets/regent-cli_1.x-linux-arm64"))),
		]

expect {
	versioned = |from| asset(attrs_for("linux", "x64").append(("version_from", from)))
	linux_x64 = ["OUT='dist/release-assets'", "ASSET='regent-linux-x64'", "OS='linux'", "ARCH='x64'", "ELF_WANT='003e'", "MACHO_WANT='01000007'"]
	info = { path: "dist/release-assets/regent-linux-x64", version_file: "dist/release-assets/regent-linux-x64.version" }
	[versioned(String("package.json")), versioned(Array([String("it's \$meta.json"), String("release")]))].map(step_of)
		== [
			Ok((rendered(linux_x64, ["VERSION_JSON='apps/regent/package.json'", "VERSION_FIELD='version'"]), ["bun"], info)),
			Ok((rendered(linux_x64, ["VERSION_JSON='apps/regent/it'\\''s \$meta.json'", "VERSION_FIELD='release'"]), ["bun"], info)),
		]
}

expect {
	bad_out_dir = Err("attribute 'out_dir' must be a workspace-relative path without '..'")
	bad_version_from = Err("attribute 'version_from' must be a JSON file, optionally followed by a field name")
	[
		asset(attrs_for("windows", "x64")),
		asset(attrs_for("linux", "riscv64")),
		asset(attrs_for("linux", "x64").drop_last(1)),
		asset([("asset_name", String("re gent")), ("os", String("linux")), ("arch", String("x64"))]),
		asset([("asset_name", String(".hidden")), ("os", String("linux")), ("arch", String("x64"))]),
		asset(attrs_for("linux", "x64").append(("out_dir", String("../elsewhere")))),
		asset(attrs_for("linux", "x64").append(("out_dir", String("/tmp/x")))),
		asset(attrs_for("linux", "x64").append(("out_dir", String("")))),
		asset(attrs_for("linux", "x64").append(("version_from", String("")))),
		asset(attrs_for("linux", "x64").append(("version_from", Array([String("a.json"), String("b"), String("c")])))),
		{ ..asset(attrs_for("linux", "x64")), deps: [] },
	].map(step_of)
		== [
			Err("attribute 'os' must be 'linux' or 'darwin', got 'windows'"),
			Err("attribute 'arch' must be 'x64' or 'arm64', got 'riscv64'"),
			Err("missing required string attribute 'arch'"),
			Err("attribute 'asset_name' must be letters, digits, '.', '_' or '-', got 're gent'"),
			Err("attribute 'asset_name' must be letters, digits, '.', '_' or '-', got '.hidden'"),
			bad_out_dir,
			bad_out_dir,
			bad_out_dir,
			bad_version_from,
			bad_version_from,
			Err("deps must include a target that provides ExecutableInfo (for example a bun_compile target)"),
		]
}

expect
	Rule.execs_of(rule(asset(attrs_for("linux", "x64")))) == Ok([Any])
