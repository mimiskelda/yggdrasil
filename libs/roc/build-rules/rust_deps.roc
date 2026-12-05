app [declared_providers, rule] { pf: platform "platform/main.roc" }

import pf.Action
import pf.Rule exposing [Input, Output]
import pf.Attr
import pf.Rust
import pf.Target
import pf.Toolchain

declared_providers = ["DefaultInfo", "RustDepsInfo"]

rule : Input -> Try(Output, Str)
rule = |input| {
	mode = deps_mode(input)?
	triples = deps_targets(input, mode)?
	manifests = Toolchain.src_args(input)?
	match manifests.find_first(|m| !m.ends_with("Cargo.toml") or m.contains(" ")) {
		Ok(m) => Err("attribute 'srcs' must name only workspace crates' Cargo.toml files, got '${m}'")
		Err(_) => {
			runtime = Rust.zig_cc_runtime(input)?
			archive = Target.qualify(input, "${input.name}.tar.xz")
			action =
				Action.new(0)
					.steps(Rust.prelude(Host, runtime))
					.steps(Rust.deps_steps(mode, triples, manifests, archive))
					.toolchains(Rust.toolchains)
					.build()
			Ok({
				depsets: [Target.inputs_depset(input), { direct: [], generated: action.outputs, transitive: [] }],
				actions: [action],
				run_spec: None,
				providers: [Target.default_info(1), Rust.deps_provider({ archive, mode })],
				externals: [],
			})
		}
	}
}

deps_mode : Input -> Try(Rust.DepsMode, Str)
deps_mode = |input|
	match Attr.required_string(input, "mode")? {
		"test" => Ok(Test)
		"clippy" => Ok(Clippy)
		"build" =>
			match Attr.string_or(input, "profile", "release") {
				"" => Err("attribute 'profile' must not be empty")
				profile => Ok(Build(profile))
			}
		other => Err("attribute 'mode' must be test, clippy or build, got '${other}'")
	}

deps_targets : Input, Rust.DepsMode -> Try(List(Rust.CargoTarget), Str)
deps_targets = |input, mode|
	match mode {
		Build(_) => {
			names = Attr.optional_string_list(input, "targets")?
			if names.is_empty() {
				Ok([Host])
			} else {
				names.map_try(
					|name|
						if name == "host" {
							Ok(Host)
						} else if Rust.cargo_targets.any(|(rust, _)| rust == name) {
							Ok(Triple(name))
						} else {
							Err("attribute 'targets' must name host or ${Str.join_with(Rust.cargo_targets.map(|(rust, _)| rust), ", ")}, got '${name}'")
						},
				)
			}
		}
		_ =>
			match (Attr.get(input, "targets"), Attr.get(input, "profile")) {
				(Err(Absent), Err(Absent)) => Ok([Host])
				_ => Err("attributes 'targets' and 'profile' apply to mode build only")
			}
	}

deps_input = |attrs| Rule.with_attrs({ ..Rule.blank_input, name: "cargo-deps-release", srcs: ["libs/rust/a/Cargo.toml", "libs/rust/b/Cargo.toml"], src_artifact_ids: [4, 5], deps: [Rust.runtime_dep] }, attrs)

expect
	match rule(deps_input([("mode", String("build")), ("targets", Array([String("host"), String("aarch64-unknown-linux-gnu")]))])) {
		Ok({ actions: [action], providers: [_, info], run_spec: None, .. }) =>
			(action.argv == Action.render(Rust.prelude(Host, Runtime("zig-cc-runtime")).concat(Rust.deps_steps(Build("release"), [Host, Triple("aarch64-unknown-linux-gnu")], ["libs/rust/a/Cargo.toml", "libs/rust/b/Cargo.toml"], "cargo-deps-release.tar.xz")), Sandbox))
				and (action.outputs == ["cargo-deps-release.tar.xz"])
				and (action.toolchains == ["rust", "cargo_crates", "zig"])
				and (info == Rust.deps_provider({ archive: "cargo-deps-release.tar.xz", mode: Build("release") }))
				and (Rust.cargo_deps({ ..Rule.blank_input, deps: [{ label: "//:cargo-deps-release", providers: [Target.default_info(1), info] }] }, Build("release")) == Ok(Deps("cargo-deps-release.tar.xz")))
		_ => Bool.False
	}

expect
	[
		deps_input([]),
		deps_input([("mode", String("check"))]),
		deps_input([("mode", String("test")), ("targets", Array([String("host")]))]),
		deps_input([("mode", String("build")), ("targets", Array([String("x86_64-unknown-linux-musl")]))]),
		{ ..deps_input([("mode", String("test"))]), srcs: ["libs/rust/a/src/lib.rs"] },
	].map(|input| rule(input).map_ok(|_| {}))
		== [
			Err("missing required string attribute 'mode'"),
			Err("attribute 'mode' must be test, clippy or build, got 'check'"),
			Err("attributes 'targets' and 'profile' apply to mode build only"),
			Err("attribute 'targets' must name host or x86_64-unknown-linux-gnu, aarch64-unknown-linux-gnu, x86_64-apple-darwin, aarch64-apple-darwin, got 'x86_64-unknown-linux-musl'"),
			Err("attribute 'srcs' must name only workspace crates' Cargo.toml files, got 'libs/rust/a/src/lib.rs'"),
		]
