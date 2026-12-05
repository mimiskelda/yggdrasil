import Rule exposing [Dep, DepsetDecl, Input, Output, Provider, ProviderValue, blank_input]

Target :: [].{

	dep_files : Input -> List(U64)
	dep_files = |input|
		input.deps.keep_oks(
			|dep| {
				info = provider(dep, "DefaultInfo")?
				match Target.provider_field(info, "files") {
					Ok(Depset(id)) => Ok(id)
					_ => Err(NotFound)
				}
			},
		)

	dep_providers : Input, Str, (Provider -> Try(a, [Malformed])) -> Try(List(a), Str)
	dep_providers = |input, name, decode|
		input.deps.fold_try(
			[],
			|acc, dep|
				match provider(dep, name) {
					Err(_) => Ok(acc)
					Ok(p) =>
						match decode(p) {
							Ok(value) => Ok(acc.append(value))
							Err(Malformed) => Err("dep ${dep.label} has a malformed ${name} provider")
						}
				},
		)

	provider_field : Provider, Str -> Try(ProviderValue, [Absent])
	provider_field = |p, key|
		p.fields.find_first(|f| f.key == key)
			.map_ok(|f| f.value)
			.map_err(|_| Absent)

	src_exec_paths : Input -> List(Str)
	src_exec_paths = |input|
		if input.pkg.is_empty() {
			input.srcs
		} else {
			input.srcs.map(|src| "${input.pkg}/${src}")
		}

	qualify : Input, Str -> Str
	qualify = |input, path|
		if input.pkg.is_empty() or path.starts_with("${input.pkg}/") {
			path
		} else {
			"${input.pkg}/${path}"
		}

	workspace_path : Input, Str -> Str
	workspace_path = |input, path|
		if input.pkg.is_empty() {
			path
		} else if path == "." {
			input.pkg
		} else {
			"${input.pkg}/${path}"
		}

	input_exec_paths : Input -> List(Str)
	input_exec_paths = |input| {
		dep_paths = Target.dep_files(input).join_map(|id| depset_files(input, id))
		dedup(dep_paths.concat(Target.src_exec_paths(input)))
	}

	inputs_depset : Input -> DepsetDecl
	inputs_depset = |input| { direct: input.src_artifact_ids, generated: [], transitive: Target.dep_files(input) }

	external_path : Input, Str, Str -> Try(Str, Str)
	external_path = |input, tool, exe|
		match input.externals.find_first(|e| e.key == tool) {
			Err(_) => Err("unknown WORKSPACE.kdl http_archive external '${tool}'")
			Ok(ext) => {
				dir = trim_trailing_slashes(ext.value)
				if exe.is_empty() {
					Ok(dir)
				} else {
					Ok("${dir}/${trim_leading_slashes(exe)}")
				}
			}
		}

	default_info : U64 -> Provider
	default_info = |index| { name: "DefaultInfo", fields: [{ key: "files", value: Depset(index) }] }

	test_info : Provider
	test_info = { name: "TestInfo", fields: [] }

	as_test : Output -> Output
	as_test = |out| { ..out, providers: out.providers.append(Target.test_info) }

	with_marker : Output, Str -> Output
	with_marker = |out, name| { ..out, providers: out.providers.append({ name, fields: [] }) }

	as_check : Output -> Output
	as_check = |out| Target.with_marker(out, "CheckInfo")

	as_fix : Output -> Output
	as_fix = |out| Target.with_marker(out, "FixInfo")

	as_all_packages : Output -> Output
	as_all_packages = |out| Target.with_marker(out, "AllPackagesInfo")

	as_workspace : Output -> Output
	as_workspace = |out| Target.with_marker(out, "WorkspaceInfo")

	run_target : Input, { entrypoint : List(Str), pass_through_env : List(Str), externals : List(Str), toolchains : List(Str) } -> Output
	run_target = |input, spec| {
		depsets: [Target.inputs_depset(input)],
		actions: [],
		run_spec: Some({ entrypoint: spec.entrypoint, pass_through_env: spec.pass_through_env, input_depset: 0, toolchains: spec.toolchains, exec: Any }),
		providers: [Target.default_info(0)],
		externals: spec.externals,
	}

	on_target : Output -> Output
	on_target = |out| {
		..Target.run_on_target(out),
		actions: out.actions.map(|a| { ..a, exec: Target }),
	}

	on_target_if : Output, Bool -> Output
	on_target_if = |out, native| if (native) Target.on_target(out) else out

	run_on_target : Output -> Output
	run_on_target = |out| {
		..out,
		run_spec: match out.run_spec {
			Some(spec) => Some({ ..spec, exec: Target })
			None => None
		},
	}

	source_group : Input -> Output
	source_group = |input| {
		depsets: [Target.inputs_depset(input)],
		actions: [],
		run_spec: None,
		providers: [Target.default_info(0)],
		externals: [],
	}
}

provider : Dep, Str -> Try(Provider, [NotFound])
provider = |dep, name| dep.providers.find_first(|p| p.name == name).map_err(|_| NotFound)

depset_files : Input, U64 -> List(Str)
depset_files = |input, id|
	input.depset_files.find_first(|e| e.key == id).map_ok(|e| e.value).ok_or([])

dedup : List(Str) -> List(Str)
dedup = |items| {
	(_, unique) = items.fold(
		(Set.with_capacity(items.len()), List.with_capacity(items.len())),
		|(seen, out), item|
			if seen.contains(item) {
				(seen, out)
			} else {
				(seen.insert(item), out.append(item))
			},
	)
	unique
}

trim_trailing_slashes : Str -> Str
trim_trailing_slashes = |s|
	if s.ends_with("/") and s.count_utf8_bytes() > 1 {
		trim_trailing_slashes(s.drop_suffix("/"))
	} else {
		s
	}

trim_leading_slashes : Str -> Str
trim_leading_slashes = |s|
	if (s.starts_with("/")) trim_leading_slashes(s.drop_prefix("/")) else s

files_dep = |label, id| {
	label,
	providers: [{ name: "DefaultInfo", fields: [{ key: "files", value: Depset(id) }, { key: "output", value: String("x") }] }],
}

sample : Input
sample = {
	..blank_input,
	pkg: "libs/ts/result",
	srcs: ["index.ts", "a/b.ts"],
	src_artifact_ids: [7, 8],
	deps: [
		files_dep("//a:a", 5),
		{ label: "//b:b", providers: [{ name: "OtherInfo", fields: [{ key: "files", value: Depset(9) }] }] },
		{ label: "//c:c", providers: [{ name: "DefaultInfo", fields: [{ key: "files", value: String("nope") }] }] },
		files_dep("//d:d", 2),
	],
	externals: [
		{ key: "tool_macos_arm64", value: ".sindri/tools/tool_macos_arm64-d31a59e3b115/" },
		{ key: "tool_macos_arm64_v2", value: "v2" },
	],
	depset_files: [
		{ key: 2, value: ["libs/ts/result/index.ts", "d/two.ts", "shared.ts"] },
		{ key: 5, value: ["shared.ts", "a/one.ts"] },
	],
}

root : Input
root = { ..sample, pkg: "" }

expect {
	inputs = { direct: [7, 8], generated: [], transitive: [5, 2] }
	(Target.dep_files(sample) == [5, 2])
		and (Target.inputs_depset(sample) == inputs)
		and (Target.input_exec_paths(sample) == ["shared.ts", "a/one.ts", "libs/ts/result/index.ts", "d/two.ts", "libs/ts/result/a/b.ts"])
		and (Target.input_exec_paths(root) == ["shared.ts", "a/one.ts", "libs/ts/result/index.ts", "d/two.ts", "index.ts", "a/b.ts"])
		and (Target.source_group(sample) == { depsets: [inputs], actions: [], run_spec: None, providers: [Target.default_info(0)], externals: [] })
		and (
			Target.run_target(sample, { entrypoint: ["x"], pass_through_env: ["PATH"], externals: ["tool"], toolchains: ["bun"] })
				== {
					depsets: [inputs],
					actions: [],
					run_spec: Some({ entrypoint: ["x"], pass_through_env: ["PATH"], input_depset: 0, toolchains: ["bun"], exec: Any }),
					providers: [{ name: "DefaultInfo", fields: [{ key: "files", value: Depset(0) }] }],
					externals: ["tool"],
				}
		)
}

expect {
	(Target.src_exec_paths(sample) == ["libs/ts/result/index.ts", "libs/ts/result/a/b.ts"])
		and (Target.src_exec_paths(root) == ["index.ts", "a/b.ts"])
		and ([".", "native/cli.ts"].map(|p| Target.workspace_path(sample, p)) == ["libs/ts/result", "libs/ts/result/native/cli.ts"])
		and ([".", "scripts"].map(|p| Target.workspace_path(root, p)) == [".", "scripts"])
		and (["out.txt", "libs/ts/result/out.txt", "libs/ts/resultx/out.txt", "libs/ts/result"].map(|p| Target.qualify(sample, p))
			== ["libs/ts/result/out.txt", "libs/ts/result/out.txt", "libs/ts/result/libs/ts/resultx/out.txt", "libs/ts/result/libs/ts/result"])
		and (Target.qualify(root, "out.txt") == "out.txt")
}

expect {
	group = Target.source_group(sample)
	marked = |name| { ..group, providers: [Target.default_info(0), { name, fields: [] }] }
	(Target.as_test(group) == marked("TestInfo"))
		and (Target.as_check(group) == marked("CheckInfo"))
		and (Target.as_fix(group) == marked("FixInfo"))
		and (Target.as_all_packages(group) == marked("AllPackagesInfo"))
		and (Target.as_workspace(group) == marked("WorkspaceInfo"))
}

expect
	(Target.external_path(sample, "tool_macos_arm64", "/bin/tool") == Ok(".sindri/tools/tool_macos_arm64-d31a59e3b115/bin/tool"))
		and (Target.external_path(sample, "tool_macos_arm64_v2", "") == Ok("v2"))
		and (Target.external_path(sample, "nope", "tool") == Err("unknown WORKSPACE.kdl http_archive external 'nope'"))

expect {
	path = |p|
		match Target.provider_field(p, "path") {
			Ok(String(s)) => Ok(s)
			_ => Err(Malformed)
		}
	exe = |label, value| { label, providers: [Target.default_info(1), { name: "ExeInfo", fields: [{ key: "path", value }] }] }
	(Target.dep_providers({ ..sample, deps: [exe("//a:a", String("a")), files_dep("//b:b", 1), exe("//c:c", String("c"))] }, "ExeInfo", path) == Ok(["a", "c"]))
		and (Target.dep_providers(sample, "ExeInfo", path) == Ok([]))
		and (Target.dep_providers({ ..sample, deps: [exe("//a:a", String("a")), exe("//bad:x", Integer(1))] }, "ExeInfo", path) == Err("dep //bad:x has a malformed ExeInfo provider"))
}
