app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action exposing [Step]
import pf.Cmd
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Exec
import pf.Rust
import pf.Target
import pf.Toolchain
import pf.Zig

declared_providers = ["DefaultInfo", "ExecutableInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	output_path = Attr.required_string(input, "output_path")?
	binary = Attr.string_or(input, "binary", basename(output_path))
	optimize = Attr.string_or(input, "optimize", "ReleaseFast")
	flags = Attr.optional_string_list(input, "flags")?
	links = Rust.zig_links(input)?
	if binary.is_empty() {
		Err("attribute 'binary' must name the installed executable")
	} else {
		build =
			Cmd.new("zig")
				.arg("build")
				.opt_eq("-Doptimize", optimize)
				.args([Opt("--prefix", Env("PREFIX"))])
				.args(links.map(|(option, archive)| OptEq("-D${option}", In(archive))))
				.args(flags.map(|f| Lit(f)))
				.rest()
				.in_dir(input.pkg)
		out = Toolchain.run_target(input, "zig", steps(build, binary, output_path))
		Ok(Exec.add_provider(Target.on_target_if(out, Zig.native_flags(flags)), { path: output_path }))
	}
}

basename : Str -> Str
basename = |path| path.split_on("/").last().ok_or("")

steps : Cmd, Str, Str -> List(Step)
steps = |build, binary, output_path| [
	TempDir("PREFIX"),
	Run(build),
	MkdirParent(Out(output_path)),
	Script(["rm -f \"\$OUT\"", "cp \"\$PREFIX/bin/\$BIN\" \"\$OUT\"", "chmod 755 \"\$OUT\""], [("BIN", Lit(binary)), ("OUT", Out(output_path))]),
]

native = |attrs| Rule.with_attrs({ ..Rule.blank_input, pkg: "apps/sindri" }, attrs)

required = [("output_path", String("dist/sindri"))]

entrypoint_of = |input| Rule.run_spec_of(rule(input)).map_ok(|spec| spec.entrypoint)

compile_lines : List(Str)
compile_lines = [
	"set -eu",
	"cd \"\$SINDRI_WORKSPACE_ROOT\"",
	"PREFIX=\"\$(mktemp -d \"\${TMPDIR:-/tmp}/sindri.XXXXXX\")\"",
	"trap 'rm -rf \"\$PREFIX\"' EXIT",
	"(cd 'apps/sindri' && 'zig' 'build' '-Doptimize=ReleaseFast' '--prefix' \"\$PREFIX\" \"\$@\")",
	"mkdir -p \"\$(dirname 'dist/sindri')\"",
	"BIN='sindri'",
	"OUT='dist/sindri'",
	"rm -f \"\$OUT\"",
	"cp \"\$PREFIX/bin/\$BIN\" \"\$OUT\"",
	"chmod 755 \"\$OUT\"",
]

expect
	entrypoint_of(native(required)) == Ok(["/bin/sh", "-c", Str.join_with(compile_lines, "\n"), "--"])

expect {
	rust_lib = { label: "//libs/rust/ffi:ffi", providers: [Target.default_info(2), Rust.static_lib_provider({ archive: "dist/libffi.a", option: "rust-ffi", target: "", libraries: [] })] }
	input = { ..native(required.concat([("binary", String("sindri-cli")), ("optimize", String("ReleaseSmall")), ("flags", Array([String("-Dwasmtime-link=static")]))])), deps: [rust_lib] }
	build = Cmd.new("zig").arg("build").args([Lit("-Doptimize=ReleaseSmall"), Lit("--prefix"), Env("PREFIX"), Lit("-Drust-ffi=../../dist/libffi.a"), Lit("-Dwasmtime-link=static"), Rest]).in_dir("apps/sindri")
	entrypoint_of(input) == Ok(Action.render(steps(build, "sindri-cli", "dist/sindri"), Workspace))
}

expect {
	build = Cmd.new("zig").arg("build").args([Lit("-Doptimize=ReleaseFast"), Lit("--prefix"), Env("PREFIX"), Rest])
	entrypoint_of({ ..Rule.blank_input, attrs: [{ key: "output_path", value: String("app") }] }) == Ok(Action.render(steps(build, "app", "app"), Workspace))
}

expect
	[
		native([]),
		native([("output_path", String("dist/"))]),
		native(required.append(("flags", Bool(Bool.True)))),
	].map(entrypoint_of)
		== [
			Err("missing required string attribute 'output_path'"),
			Err("attribute 'binary' must name the installed executable"),
			Err("attribute 'flags' must be a string or a list of strings"),
		]

expect
	match rule({ ..native(required), src_artifact_ids: [4], srcs: ["build.zig"], deps: [{ label: "//libs/zig/kdl:lib", providers: [Target.default_info(6)] }] }) {
		Ok({ depsets, run_spec: Some(spec), providers, .. }) =>
			(depsets == [{ direct: [4], generated: [], transitive: [6] }])
				and (spec.toolchains == ["zig"])
				and providers.contains(Exec.provider({ path: "dist/sindri" }))
		_ => Bool.False
	}

expect
	[
		native(required),
		native(required.append(("flags", Array([String("-Dcpu=baseline"), String("-Dtarget=aarch64-macos.15.0")])))),
		native(required.append(("flags", Array([String("-Dcpu=baseline"), String("-Dtarget=x86_64-linux-gnu.2.31")])))),
		native(required.append(("flags", Array([String("-Dtarget=native-linux")])))),
	].map(|input| Rule.execs_of(rule(input)))
		== [Ok([Target]), Ok([Target]), Ok([Any]), Ok([Target])]
