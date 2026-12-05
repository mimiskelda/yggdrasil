app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action exposing [Step]
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Exec
import pf.Rust
import pf.Target

declared_providers = ["DefaultInfo", "ExecutableInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	target = Rust.target(input)?
	bin = Attr.string_or(input, "bin", input.name)
	profile = Attr.string_or(input, "profile", "release")
	output_path = Attr.string_or(input, "output_path", default_output(input, bin))
	if bin.is_empty() or profile.is_empty() {
		Err("attributes 'bin' and 'profile' must not be empty")
	} else {
		runtime = Rust.zig_cc_runtime(input)?
		deps = Rust.cargo_deps(input, Build(profile))?
		b = { cargo_package: Rust.package_name(input), bin, profile, output_path }
		check = Rust.fresh_deps_check(input, build_cmd(b))?
		out = Rust.cached_target(input, { target, runtime, deps, steps: check.concat(build_steps(b)) })
		Ok(Exec.add_provider(Target.on_target_if(out, Rust.native(target)), { path: output_path }))
	}
}

default_output : Input, Str -> Str
default_output = |input, bin| if (input.pkg.is_empty()) "dist/${bin}" else "dist/${input.pkg}/${bin}"

build_cmd = |b| Rust.cargo("build").args([Opt("-p", Lit(b.cargo_package)), Opt("--bin", Lit(b.bin)), Opt("--profile", Lit(b.profile)), Rust.target_arg])

build_steps : { cargo_package : Str, bin : Str, profile : Str, output_path : Str } -> List(Step)
build_steps = |b| [
	Run(build_cmd(b)),
	MkdirParent(Out(b.output_path)),
	Script(
		["cp \"\$CARGO_TARGET_DIR/\$TARGET/\$PROFILE_DIR/\$BINARY\" \"\$OUT\"", "chmod 755 \"\$OUT\""],
		[("PROFILE_DIR", Lit(if (b.profile == "dev") "debug" else b.profile)), ("BINARY", Lit(b.bin)), ("OUT", Out(b.output_path))],
	),
]

bin_input = |attrs| Rule.with_attrs({ ..Rule.blank_input, pkg: "libs/rust/greet", name: "greet", srcs: ["Cargo.toml"], src_artifact_ids: [4], deps: [Rust.runtime_dep] }, attrs)

summary = |input|
	match rule(input) {
		Ok({ actions: [action], providers, .. }) => Ok((action.argv, action.outputs, providers.drop_first(1)))
		Ok(_) => Err("unexpected output")
		Err(msg) => Err(msg)
	}

expected = |cargo_target, steps, out| Ok((Action.render(Rust.prelude(cargo_target, Runtime("zig-cc-runtime")).concat(steps), Sandbox), [out], [Exec.provider({ path: out })]))

expect
	summary(bin_input([])) == expected(Host, build_steps({ cargo_package: "greet", bin: "greet", profile: "release", output_path: "dist/libs/rust/greet/greet" }), "dist/libs/rust/greet/greet")

expect
	summary(bin_input([("package", String("greet-cli")), ("bin", String("hello")), ("profile", String("dev")), ("target", String("aarch64-unknown-linux-gnu")), ("output_path", String("dist/hello"))]))
		== expected(Triple("aarch64-unknown-linux-gnu"), build_steps({ cargo_package: "greet-cli", bin: "hello", profile: "dev", output_path: "dist/hello" }), "dist/hello")

expect {
	script = Str.join_with(
		[
			"set -eu",
			"'cargo_offline' 'build' '-p' 'greet-cli' '--bin' 'hello' '--profile' 'dev' '--target' \"\$TARGET\"",
			"mkdir -p \"\$(dirname 'dist/hello')\"",
			"PROFILE_DIR='debug'",
			"BINARY='hello'",
			"OUT='dist/hello'",
			"cp \"\$CARGO_TARGET_DIR/\$TARGET/\$PROFILE_DIR/\$BINARY\" \"\$OUT\"",
			"chmod 755 \"\$OUT\"",
		],
		"\n",
	)
	(Action.render(build_steps({ cargo_package: "greet-cli", bin: "hello", profile: "dev", output_path: "dist/hello" }), Sandbox) == ["/bin/sh", "-c", script, "--"])
		and (Action.outputs(build_steps({ cargo_package: "p", bin: "b", profile: "release", output_path: "dist/b" })) == ["dist/b"])
}

expect
	[
		bin_input([("bin", String(""))]),
		bin_input([("target", String("x86_64-unknown-linux-musl"))]),
	].map(summary)
		== [
			Err("attributes 'bin' and 'profile' must not be empty"),
			Err("attribute 'target' must be one of x86_64-unknown-linux-gnu, aarch64-unknown-linux-gnu, x86_64-apple-darwin, aarch64-apple-darwin, got 'x86_64-unknown-linux-musl'"),
		]

expect
	match rule(bin_input([])) {
		Ok({ actions: [{ toolchains, .. }], run_spec: Some(spec), .. }) =>
			(toolchains == ["rust", "cargo_crates", "zig"])
				and (spec.entrypoint == Action.render([CopyToWorkspace(["dist/libs/rust/greet/greet"])], Workspace))
		_ => Bool.False
	}

expect
	[
		bin_input([]),
		bin_input([("target", String("aarch64-apple-darwin"))]),
		bin_input([("target", String("x86_64-unknown-linux-gnu"))]),
	].map(|input| Rule.execs_of(rule(input)))
		== [Ok([Target, Target]), Ok([Target, Target]), Ok([Any, Any])]
