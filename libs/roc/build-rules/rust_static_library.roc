app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action exposing [Step]
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Rust
import pf.Target

declared_providers = ["DefaultInfo", "RustStaticLibInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	target = Rust.target(input)?
	output_path = Attr.string_or(input, "output_path", default_output(input))
	option = Attr.string_or(input, "zig_option", input.name)
	if option.is_empty() or option.contains("=") {
		Err("attribute 'zig_option' must be a zig build option name, got '${option}'")
	} else {
		runtime = Rust.zig_cc_runtime(input)?
		deps = Rust.cargo_deps(input, Build("release"))?
		check = Rust.fresh_deps_check(input, build_cmd(Rust.package_name(input)))?
		out = Rust.cached_target(input, { target, runtime, deps, steps: check.concat(build_steps(Rust.package_name(input), output_path)) })
		info = { archive: output_path, option, target: Rust.triple_or_host(target), libraries: Rust.link_libraries(target) }
		Ok(Target.on_target_if({ ..out, providers: out.providers.append(Rust.static_lib_provider(info)) }, Rust.native(target)))
	}
}

default_output : Input -> Str
default_output = |input| {
	dir = if (input.pkg.is_empty()) "dist" else "dist/${input.pkg}"
	"${dir}/lib${input.name.replace_each("-", "_")}.a"
}

build_cmd = |cargo_package| Rust.cargo("build").args([Opt("-p", Lit(cargo_package)), Lit("--lib"), Lit("--release"), Rust.target_arg])

build_steps : Str, Str -> List(Step)
build_steps = |cargo_package, output_path| [
	Run(build_cmd(cargo_package)),
	MkdirParent(Out(output_path)),
	OnlyFile("\$CARGO_TARGET_DIR/\$TARGET/release", ".a", Out(output_path)),
]

lib = |attrs| Rule.with_attrs({ ..Rule.blank_input, pkg: "libs/rust/ffi-core", name: "ffi-core", srcs: ["Cargo.toml"], src_artifact_ids: [4], deps: [Rust.runtime_dep] }, attrs)

summary = |input|
	match rule(input) {
		Ok({ actions: [action], providers, .. }) => Ok((action.argv, action.outputs, providers.drop_first(1)))
		Ok(_) => Err("unexpected output")
		Err(msg) => Err(msg)
	}

expected = |cargo_target, cargo_package, out, info| Ok((Action.render(Rust.prelude(cargo_target, Runtime("zig-cc-runtime")).concat(build_steps(cargo_package, out)), Sandbox), [out], [Rust.static_lib_provider(info)]))

expect
	summary(lib([]))
		== expected(Host, "ffi-core", "dist/libs/rust/ffi-core/libffi_core.a", { archive: "dist/libs/rust/ffi-core/libffi_core.a", option: "ffi-core", target: "", libraries: [] })

expect
	summary(lib([("package", String("ffi")), ("target", String("x86_64-unknown-linux-gnu")), ("output_path", String("dist/linux/libffi.a")), ("zig_option", String("rust-ffi"))]))
		== expected(Triple("x86_64-unknown-linux-gnu"), "ffi", "dist/linux/libffi.a", { archive: "dist/linux/libffi.a", option: "rust-ffi", target: "x86_64-unknown-linux-gnu", libraries: ["c", "unwind"] })

expect {
	script = Str.join_with(
		[
			"set -eu",
			"'cargo_offline' 'build' '-p' 'ffi' '--lib' '--release' '--target' \"\$TARGET\"",
			"mkdir -p \"\$(dirname 'dist/libffi.a')\"",
			"sindri_only=",
			"for sindri_f in \"\$CARGO_TARGET_DIR/\$TARGET/release\"/*'.a'; do",
			"  [ -f \"\$sindri_f\" ] || continue",
			"  [ -z \"\$sindri_only\" ] || { printf 'more than one %s file in %s\\n' '.a' \"\$CARGO_TARGET_DIR/\$TARGET/release\" >&2; exit 1; }",
			"  sindri_only=\"\$sindri_f\"",
			"done",
			"[ -n \"\$sindri_only\" ] || { printf 'no %s file in %s\\n' '.a' \"\$CARGO_TARGET_DIR/\$TARGET/release\" >&2; exit 1; }",
			"cp \"\$sindri_only\" 'dist/libffi.a'",
		],
		"\n",
	)
	Action.render(build_steps("ffi", "dist/libffi.a"), Sandbox) == ["/bin/sh", "-c", script, "--"]
}

expect
	[
		lib([("zig_option", String("a=b"))]),
		lib([("zig_option", String(""))]),
		lib([("target", String("wasm32-unknown-unknown"))]),
	].map(summary)
		== [
			Err("attribute 'zig_option' must be a zig build option name, got 'a=b'"),
			Err("attribute 'zig_option' must be a zig build option name, got ''"),
			Err("attribute 'target' must be one of x86_64-unknown-linux-gnu, aarch64-unknown-linux-gnu, x86_64-apple-darwin, aarch64-apple-darwin, got 'wasm32-unknown-unknown'"),
		]

expect
	match rule(lib([])) {
		Ok({ actions: [{ toolchains, .. }], run_spec: Some(spec), .. }) =>
			(toolchains == ["rust", "cargo_crates", "zig"])
				and (spec.entrypoint == Action.render([CopyToWorkspace(["dist/libs/rust/ffi-core/libffi_core.a"])], Workspace))
		_ => Bool.False
	}

expect
	[
		lib([]),
		lib([("target", String("x86_64-apple-darwin"))]),
		lib([("target", String("aarch64-unknown-linux-gnu"))]),
	].map(|input| Rule.execs_of(rule(input)))
		== [Ok([Target, Target]), Ok([Target, Target]), Ok([Any, Any])]
