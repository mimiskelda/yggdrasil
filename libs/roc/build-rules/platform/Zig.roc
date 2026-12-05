
import Action exposing [Step]
import Cmd exposing [Arg]
import Rule exposing [Input, Output, Provider]
import Attr
import JsonValue
import Rust
import Target

Zig :: [].{

	native_flags : List(Str) -> Bool
	native_flags = |flags|
		flags
			.keep_if(|f| f.starts_with("-Dtarget="))
			.all(|f| f.contains("macos") or f.drop_prefix("-Dtarget=").split_on("-").contains("native"))

	target : Input, { step : Str, archive : Str, install : [NoInstall, Install({ option : Str, outs : List(Str), args : List(Str) })] } -> Try(Output, Str)
	target = |input, spec| {
		prefix = Target.qualify(input, input.name)
		install =
			match spec.install {
				NoInstall => { outs: [], args: [], providers: [] }
				Install(i) => { outs: i.outs.map(|out| "${prefix}/${out}"), args: [Opt("--prefix", Lit(input.name))].concat(i.args.map(|a| Lit(a))), providers: [Zig.prefix_info(i.option, prefix)] }
			}
		builds_only = !spec.archive.is_empty() or !install.providers.is_empty()
		hermetic = if (builds_only) Bool.True else Attr.bool_or(input, "hermetic", Bool.True)?
		network = Attr.bool_or(input, "requires_network", Bool.False)?
		extra = Attr.optional_string_list(input, "toolchains")?
		options = Attr.optional_string_list(input, "toolchain_options")?.fold_try([], |acc, entry| parse_option(entry).map_ok(|o| acc.append(o)))?
		toolchains = ["zig"].concat(extra).concat(options.map(|(_, tool)| tool)).fold_try([], add_toolchain)?
		links = Rust.zig_links(input)?.map(|(option, archive)| OptEq("-D${option}", In(archive)))
		prefixes = Target.dep_providers(input, prefix_info_name, decode_prefix_info)?.map(|p| OptEq("-D${p.option}", In(p.prefix)))
		seeds = Target.dep_providers(input, cache_info_name, decode_cache_info)?
		toolchain_args = options.map(|(option, tool)| OptEq("-D${option}", Toolchain(tool)))
		zig_build = Zig.build(input.pkg, spec.step).args(links)
		if hermetic {
			cache_steps = if (spec.archive.is_empty()) [] else Zig.archive_steps(spec.archive)
			steps =
				Zig.prelude(seeds)
					.append(Run(Zig.fetch(input.pkg)))
					.append(Run(zig_build.args(prefixes).args(toolchain_args).args(install.args)))
					.concat(cache_steps)
			built = Action.new(0).steps(steps).toolchains(toolchains).extra_outputs(install.outs)
			action = (if (spec.archive.is_empty()) built else built.env(Rust.zig_cache_epoch.key, Rust.zig_cache_epoch.value)).build()
			Ok({
				depsets: [Target.inputs_depset(input), { direct: [], generated: action.outputs, transitive: [] }],
				actions: [{ ..action, platform_properties: if (network) [{ key: "requires-network", value: "true" }] else [] }],
				run_spec: if (builds_only) None else Some({ entrypoint: Action.render([StopUnlessArgs, Run(zig_build.args(toolchain_args).rest())], Workspace), pass_through_env, input_depset: 1, toolchains, exec: Any }),
				providers: (if (spec.archive.is_empty()) [Target.default_info(1)] else [Target.default_info(1), Zig.cache_info(spec.archive)]).concat(install.providers),
				externals: [],
			})
		} else {
			Ok(Target.run_target(input, { entrypoint: Action.render([Run(zig_build.args(toolchain_args).rest())], Workspace), pass_through_env, externals: [], toolchains }))
		}
	}

	build : Str, Str -> Cmd
	build = |pkg, step| Cmd.new("zig").arg("build").arg(step).opt("--summary", "all").in_dir(pkg)

	fetch : Str -> Cmd
	fetch = |pkg| Cmd.new("zig").arg("build").flag("--fetch").in_dir(pkg)

	prelude : List(Str) -> List(Step)
	prelude = |seeds| [Scratch(["HOME", "ZIG_GLOBAL_CACHE_DIR"]), AbsolutePath].concat(seeds.map(|archive| Untar(In(archive), "\$ZIG_GLOBAL_CACHE_DIR")))

	archive_steps : Str -> List(Step)
	archive_steps = |archive| [Script(["rm -rf \"\$ZIG_GLOBAL_CACHE_DIR/tmp\""], []), Tar("\$ZIG_GLOBAL_CACHE_DIR", Out(archive))]

	cache_info : Str -> Provider
	cache_info = |archive| { name: cache_info_name, fields: [{ key: "archive", value: String(archive) }] }

	prefix_info : Str, Str -> Provider
	prefix_info = |option, prefix| { name: prefix_info_name, fields: [{ key: "option", value: String(option) }, { key: "prefix", value: String(prefix) }] }
}

prefix_info_name : Str
prefix_info_name = "ZigPrefixInfo"

decode_prefix_info : Provider -> Try({ option : Str, prefix : Str }, [Malformed])
decode_prefix_info = |p|
	match (Target.provider_field(p, "option"), Target.provider_field(p, "prefix")) {
		(Ok(String(option)), Ok(String(prefix))) => Ok({ option, prefix })
		_ => Err(Malformed)
	}

cache_info_name : Str
cache_info_name = "ZigCacheInfo"

decode_cache_info : Provider -> Try(Str, [Malformed])
decode_cache_info = |p|
	match Target.provider_field(p, "archive") {
		Ok(String(archive)) => Ok(archive)
		_ => Err(Malformed)
	}

pass_through_env : List(Str)
pass_through_env = ["PATH", "HOME", "TMPDIR", "TERM", "NO_COLOR", "SINDRI_*", "ZIG_*"]

parse_option : Str -> Try((Str, Str), Str)
parse_option = |entry| {
	invalid = Err("attribute 'toolchain_options' entries must be '<option>=<toolchain>', got '${entry}'")
	match entry.split_on("=") {
		[option, tool] =>
			if is_option(option) and is_toolchain(tool) {
				Ok((option, tool))
			} else {
				invalid
			}
		_ => invalid
	}
}

add_toolchain : List(Str), Str -> Try(List(Str), Str)
add_toolchain = |acc, tool|
	if !is_toolchain(tool) {
		Err("attribute 'toolchains' must name WORKSPACE.kdl toolchains, got '${tool}'")
	} else if acc.contains(tool) {
		Ok(acc)
	} else {
		Ok(acc.append(tool))
	}

is_option : Str -> Bool
is_option = |s| {
	bytes = s.to_utf8()
	!bytes.is_empty() and bytes.all(|b| is_lower(b) or (b >= 'A' and b <= 'Z') or is_digit(b) or b == '_' or b == '-' or b == '.')
}

is_toolchain : Str -> Bool
is_toolchain = |s|
	match s.to_utf8() {
		[first, .. as rest] => is_lower(first) and rest.all(|b| is_lower(b) or is_digit(b) or b == '_')
		[] => Bool.False
	}

is_lower = |b| b >= 'a' and b <= 'z'

is_digit = |b| b >= '0' and b <= '9'

kdl_input : Input
kdl_input = { ..Rule.blank_input, pkg: "libs/zig/kdl", name: "test", deps: [{ label: "//libs/zig/kdl:lib", providers: [Target.default_info(6)] }] }

test_target = |input| Zig.target(input, { step: "test", archive: "", install: NoInstall })

script_argv : List(Str) -> List(Str)
script_argv = |lines| ["/bin/sh", "-c", Str.join_with(lines, "\n"), "--"]

app_attrs : List((Str, JsonValue))
app_attrs = [
	("toolchains", Array([String("roc"), String("zig")])),
	("toolchain_options", Array([String("wasmtime-prefix=wasmtime")])),
	("requires_network", Bool(Bool.True)),
]

app_input : Input
app_input = Rule.with_attrs(
	{
		..Rule.blank_input,
		pkg: "apps/app",
		name: "test",
		deps: [
			{ label: "//libs/rust/ffi:ffi", providers: [Target.default_info(2), Rust.static_lib_provider({ archive: "dist/libffi.a", option: "rust-ffi", target: "", libraries: [] })] },
			{ label: "//libs/zig/curl:c-libs", providers: [Target.default_info(3), Zig.prefix_info("curl-prebuilt", "libs/zig/curl/c-libs")] },
			{ label: "//libs/zig/curl:zig-cache", providers: [Target.default_info(4), Zig.cache_info("libs/zig/curl/zig-cache.tar.xz")] },
		],
	},
	app_attrs,
)

test_action_lines : List(Str)
test_action_lines = [
	"set -eu",
	"case \"\$SINDRI_TOOLCHAIN_WASMTIME\" in /*) ;; *) SINDRI_TOOLCHAIN_WASMTIME=\"\$PWD/\$SINDRI_TOOLCHAIN_WASMTIME\" ;; esac",
	"export TMPDIR=/tmp HOME=\"\$PWD/.sindri-home\" ZIG_GLOBAL_CACHE_DIR=\"\$PWD/.sindri-zig-cache\"",
	"mkdir -p \"\$HOME\" \"\$ZIG_GLOBAL_CACHE_DIR\"",
	"set -f",
	"sindri_path=",
	"IFS=:",
	"for sindri_d in \$PATH; do case \"\$sindri_d\" in /*) ;; *) sindri_d=\"\$PWD/\$sindri_d\" ;; esac; sindri_path=\"\${sindri_path:+\$sindri_path:}\$sindri_d\"; done",
	"unset IFS",
	"set +f",
	"export PATH=\"\$sindri_path\"",
	"mkdir -p \"\$ZIG_GLOBAL_CACHE_DIR\"",
	"tar -xf 'libs/zig/curl/zig-cache.tar.xz' -C \"\$ZIG_GLOBAL_CACHE_DIR\"",
	"(cd 'apps/app' && 'zig' 'build' '--fetch')",
	"cd 'apps/app' && exec 'zig' 'build' 'test' '--summary' 'all' '-Drust-ffi=../../dist/libffi.a' '-Dcurl-prebuilt=../../libs/zig/curl/c-libs' '-Dwasmtime-prefix='\"\$SINDRI_TOOLCHAIN_WASMTIME\"",
]

cache_action_lines : List(Str)
cache_action_lines = [
	"set -eu",
	"case \"\$SINDRI_TOOLCHAIN_WASMTIME\" in /*) ;; *) SINDRI_TOOLCHAIN_WASMTIME=\"\$PWD/\$SINDRI_TOOLCHAIN_WASMTIME\" ;; esac",
	"export TMPDIR=/tmp HOME=\"\$PWD/.sindri-home\" ZIG_GLOBAL_CACHE_DIR=\"\$PWD/.sindri-zig-cache\"",
	"mkdir -p \"\$HOME\" \"\$ZIG_GLOBAL_CACHE_DIR\"",
	"set -f",
	"sindri_path=",
	"IFS=:",
	"for sindri_d in \$PATH; do case \"\$sindri_d\" in /*) ;; *) sindri_d=\"\$PWD/\$sindri_d\" ;; esac; sindri_path=\"\${sindri_path:+\$sindri_path:}\$sindri_d\"; done",
	"unset IFS",
	"set +f",
	"export PATH=\"\$sindri_path\"",
	"mkdir -p \"\$ZIG_GLOBAL_CACHE_DIR\"",
	"tar -xf 'libs/zig/curl/zig-cache.tar.xz' -C \"\$ZIG_GLOBAL_CACHE_DIR\"",
	"(cd 'apps/app' && 'zig' 'build' '--fetch')",
	"(cd 'apps/app' && 'zig' 'build' 'test' '--summary' 'all' '-Drust-ffi=../../dist/libffi.a' '-Dcurl-prebuilt=../../libs/zig/curl/c-libs' '-Dwasmtime-prefix='\"\$SINDRI_TOOLCHAIN_WASMTIME\")",
	"rm -rf \"\$ZIG_GLOBAL_CACHE_DIR/tmp\"",
	"mkdir -p \"\$(dirname 'apps/app/zig-cache.tar.xz')\"",
	"tar -cJf 'apps/app/zig-cache.tar.xz' -C \"\$ZIG_GLOBAL_CACHE_DIR\" .",
]

test_run_lines : List(Str)
test_run_lines = [
	"set -eu",
	"cd \"\$SINDRI_WORKSPACE_ROOT\"",
	"case \"\$SINDRI_TOOLCHAIN_WASMTIME\" in /*) ;; *) SINDRI_TOOLCHAIN_WASMTIME=\"\$PWD/\$SINDRI_TOOLCHAIN_WASMTIME\" ;; esac",
	"[ \"\$#\" -gt 0 ] || exit 0",
	"cd 'apps/app' && exec 'zig' 'build' 'test' '--summary' 'all' '-Drust-ffi=../../dist/libffi.a' '-Dwasmtime-prefix='\"\$SINDRI_TOOLCHAIN_WASMTIME\" \"\$@\"",
]

expect
	match test_target(kdl_input) {
		Ok({ depsets, actions: [action], run_spec: Some(spec), providers, .. }) =>
			(depsets == [{ direct: [], generated: [], transitive: [6] }, { direct: [], generated: [], transitive: [] }])
				and (action.argv == script_argv(["set -eu", "export TMPDIR=/tmp HOME=\"\$PWD/.sindri-home\" ZIG_GLOBAL_CACHE_DIR=\"\$PWD/.sindri-zig-cache\"", "mkdir -p \"\$HOME\" \"\$ZIG_GLOBAL_CACHE_DIR\"", "set -f", "sindri_path=", "IFS=:", "for sindri_d in \$PATH; do case \"\$sindri_d\" in /*) ;; *) sindri_d=\"\$PWD/\$sindri_d\" ;; esac; sindri_path=\"\${sindri_path:+\$sindri_path:}\$sindri_d\"; done", "unset IFS", "set +f", "export PATH=\"\$sindri_path\"", "(cd 'libs/zig/kdl' && 'zig' 'build' '--fetch')", "cd 'libs/zig/kdl' && exec 'zig' 'build' 'test' '--summary' 'all'"]))
				and (action.outputs == [])
				and (action.env == [{ key: "PATH", value: "/usr/bin:/bin" }])
				and (action.platform_properties == [])
				and (action.toolchains == ["zig"])
				and (spec.entrypoint == script_argv(["set -eu", "cd \"\$SINDRI_WORKSPACE_ROOT\"", "[ \"\$#\" -gt 0 ] || exit 0", "cd 'libs/zig/kdl' && exec 'zig' 'build' 'test' '--summary' 'all' \"\$@\""]))
				and (spec.input_depset == 1)
				and spec.pass_through_env.contains("SINDRI_*")
				and (providers == [Target.default_info(1)])
		_ => Bool.False
	}

expect
	match test_target(Rule.with_attrs(kdl_input, [("hermetic", Bool(Bool.False))])) {
		Ok({ actions: [], depsets: [{ transitive: [6], .. }], run_spec: Some({ entrypoint, toolchains: ["zig"], input_depset: 0, .. }), .. }) =>
			entrypoint == script_argv(["set -eu", "cd \"\$SINDRI_WORKSPACE_ROOT\"", "cd 'libs/zig/kdl' && exec 'zig' 'build' 'test' '--summary' 'all' \"\$@\""])
		_ => Bool.False
	}

expect
	match test_target(app_input) {
		Ok({ depsets: [inputs, ..], actions: [action], run_spec: Some(spec), .. }) =>
			(inputs.transitive == [2, 3, 4])
				and (action.argv == script_argv(test_action_lines))
				and (spec.entrypoint == script_argv(test_run_lines))
				and (action.toolchains == ["zig", "roc", "wasmtime"])
				and (spec.toolchains == action.toolchains)
				and (action.platform_properties == [{ key: "requires-network", value: "true" }])
		_ => Bool.False
	}

expect
	match Zig.target(Rule.with_attrs({ ..app_input, name: "zig-cache" }, app_attrs.append(("hermetic", Bool(Bool.False)))), { step: "test", archive: "apps/app/zig-cache.tar.xz", install: NoInstall }) {
		Ok({ depsets: [_, generated], actions: [action], run_spec: None, providers, .. }) =>
			(action.argv == script_argv(cache_action_lines))
				and (action.outputs == ["apps/app/zig-cache.tar.xz"])
				and (action.env == [{ key: "PATH", value: "/usr/bin:/bin" }, Rust.zig_cache_epoch])
				and (generated.generated == action.outputs)
				and (providers == [Target.default_info(1), Zig.cache_info("apps/app/zig-cache.tar.xz")])
		_ => Bool.False
	}

expect
	[
		[("toolchain_options", String("wasmtime"))],
		[("toolchain_options", String("a=b=c"))],
		[("toolchain_options", String("opt=Wasmtime"))],
		[("toolchain_options", String("o pt=wasmtime"))],
		[("toolchains", String("../zig"))],
		[("requires_network", String("yes"))],
	].map(|attrs| test_target(Rule.with_attrs(kdl_input, attrs)).map_ok(|_| {}))
		== [
			Err("attribute 'toolchain_options' entries must be '<option>=<toolchain>', got 'wasmtime'"),
			Err("attribute 'toolchain_options' entries must be '<option>=<toolchain>', got 'a=b=c'"),
			Err("attribute 'toolchain_options' entries must be '<option>=<toolchain>', got 'opt=Wasmtime'"),
			Err("attribute 'toolchain_options' entries must be '<option>=<toolchain>', got 'o pt=wasmtime'"),
			Err("attribute 'toolchains' must name WORKSPACE.kdl toolchains, got '../zig'"),
			Err("attribute 'requires_network' must be a boolean"),
		]

expect
	match test_target({ ..kdl_input, deps: [{ label: "//bad:cache", providers: [{ name: "ZigCacheInfo", fields: [] }] }] }) {
		Err(msg) => msg == "dep //bad:cache has a malformed ZigCacheInfo provider"
		Ok(_) => Bool.False
	}
