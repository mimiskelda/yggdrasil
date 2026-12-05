import JsonValue

Rule :: [].{

	protocol_version : U32
	protocol_version = 3

	ProviderValue : [
		String(Str),
		Integer(I64),
		Boolean(Bool),
		Depset(U64),
		StringList(List(Str)),
	]

	ProviderField : { key : Str, value : ProviderValue }

	Provider : { name : Str, fields : List(ProviderField) }

	Dep : { label : Str, providers : List(Provider) }

	AttrEntry : { key : Str, value : JsonValue }

	Input : {
		label : Str,

		pkg : Str,
		name : Str,
		rule : Str,

		srcs : List(Str),

		src_artifact_ids : List(U64),

		deps : List(Dep),
		attrs : List(AttrEntry),

		externals : List({ key : Str, value : Str }),

		depset_files : List({ key : U64, value : List(Str) }),
	}

	DepsetDecl : { direct : List(U64), generated : List(Str), transitive : List(U64) }

	EnvVar : { key : Str, value : Str }

	Exec : [Any, Target]

	Action : {
		argv : List(Str),
		env : List(EnvVar),
		input_depset : U64,
		outputs : List(Str),
		platform_properties : List(EnvVar),
		toolchains : List(Str),
		exec : Exec,
	}

	RunSpec : { entrypoint : List(Str), pass_through_env : List(Str), input_depset : U64, toolchains : List(Str), exec : Exec }

	Output : {
		depsets : List(DepsetDecl),
		actions : List(Action),
		run_spec : [Some(RunSpec), None],
		providers : List(Provider),

		externals : List(Str),
	}

	run : List(U8), (Input -> Try(Output, Str)), List(Str) -> List(U8)
	run = |bytes, rule, declared|
		match (check_behaviours(declared), decode_input(bytes)) {
			(Err(msg), _) => encode_error(msg)
			(_, Err(msg)) => encode_error("invalid rule input: ${msg}")
			(Ok({}), Ok(input)) =>
				match rule(input) {
					Ok(output) =>
						match check_providers(output, declared) {
							Ok({}) => encode_output(output)
							Err(msg) => encode_error(msg)
						}
					Err(msg) => encode_error(msg)
				}
		}

	behaviours : List(Str)
	behaviours = ["TestInfo", "CheckInfo", "FixInfo", "PublishInfo", "ServeInfo"]

	check_behaviours : List(Str) -> Try({}, Str)
	check_behaviours = |declared|
		match Rule.behaviours.keep_if(|b| declared.contains(b)) {
			[] | [_] => Ok({})
			[.. as rest, last] => Err("a rule declares at most one built-in behaviour (${Str.join_with(Rule.behaviours, ", ")}); `declared_providers` has ${Str.join_with(rest, ", ")} and ${last}")
		}

	check_providers : Output, List(Str) -> Try({}, Str)
	check_providers = |out, declared| {
		names = out.providers.map(|p| p.name)
		undeclared = names.keep_if(|n| !declared.contains(n))
		missing = declared.keep_if(|n| !names.contains(n))
		if undeclared.is_empty() and missing.is_empty() {
			Ok({})
		} else {
			Err("the result's providers differ from the rule's `declared_providers` (undeclared: [${Str.join_with(undeclared, ", ")}], missing: [${Str.join_with(missing, ", ")}])")
		}
	}

	blank_input : Input
	blank_input = {
		label: "//:blank",
		pkg: "",
		name: "blank",
		rule: "",
		srcs: [],
		src_artifact_ids: [],
		deps: [],
		attrs: [],
		externals: [],
		depset_files: [],
	}

	with_attrs : Input, List((Str, JsonValue)) -> Input
	with_attrs = |input, attrs| { ..input, attrs: attrs.map(|(key, value)| { key, value }) }

	run_spec_of : Try(Output, Str) -> Try(RunSpec, Str)
	run_spec_of = |result| {
		out = result?
		match out.run_spec {
			Some(spec) => Ok(spec)
			None => Err("no run_spec")
		}
	}

	execs_of : Try(Output, Str) -> Try(List(Exec), Str)
	execs_of = |result| {
		out = result?
		run_step =
			match out.run_spec {
				Some(spec) => [spec.exec]
				None => []
			}
		Ok(out.actions.map(|a| a.exec).concat(run_step))
	}

	encode_error : Str -> List(U8)
	encode_error = |msg| JsonValue.encode(Object([("error", String(msg))]))

	decode_input : List(U8) -> Try(Input, Str)
	decode_input = |bytes| {
		doc = JsonValue.parse(bytes)?
		label = req_str(doc, "label")?
		pkg = req_str(doc, "package")?
		name = req_str(doc, "name")?
		rule = req_str(doc, "rule")?
		srcs = list_of(opt_field(doc, "srcs"), "srcs", as_str)?
		src_artifact_ids = list_of(opt_field(doc, "src_artifact_ids"), "src_artifact_ids", as_u64)?
		deps = list_of(opt_field(doc, "deps"), "deps", decode_dep)?
		attrs = members_of(opt_field(doc, "attrs"), "attrs")?.map(|(key, value)| { key, value })
		externals =
			members_of(opt_field(doc, "externals"), "externals")?
				.map_try(|(key, v)| as_str(v).map_ok(|value| { key, value }))
				.map_err(|e| "externals: ${e}")?
		depset_files =
			members_of(opt_field(doc, "depset_files"), "depset_files")?
				.map_try(
					|(k, v)| {
						key = U64.from_str(k).map_err(|_| "depset_files: invalid depset id '${k}'")?
						value = list_of(v, "depset_files.${k}", as_str)?
						Ok({ key, value })
					},
				)?
		if srcs.len() != src_artifact_ids.len() {
			Err("srcs and src_artifact_ids differ in length")
		} else {
			Ok({ label, pkg, name, rule, srcs, src_artifact_ids, deps, attrs, externals, depset_files })
		}
	}

	encode_output : Output -> List(U8)
	encode_output = |out|
		JsonValue.encode(
			Object([
				("depsets", Array(out.depsets.map(depset_json))),
				("actions", Array(out.actions.map(action_json))),
				(
					"run_spec",
					match out.run_spec {
						Some(spec) => run_spec_json(spec)
						None => Null
					},
				),
				("providers", Array(out.providers.map(provider_json))),
				("externals", strs(out.externals)),
			]),
		)
}

opt_field : JsonValue, Str -> JsonValue
opt_field = |doc, key| JsonValue.field(doc, key).ok_or(Null)

req_str : JsonValue, Str -> Try(Str, Str)
req_str = |doc, key|
	match JsonValue.field(doc, key) {
		Ok(String(s)) => Ok(s)
		_ => Err("missing or non-string field '${key}'")
	}

as_str : JsonValue -> Try(Str, Str)
as_str = |v|
	match v {
		String(s) => Ok(s)
		_ => Err("expected a string")
	}

as_u64 : JsonValue -> Try(U64, Str)
as_u64 = |v|
	match v {
		Number(n) => U64.from_str(n).map_err(|_| "expected an unsigned integer, got ${n}")
		_ => Err("expected an unsigned integer")
	}

as_i64 : JsonValue -> Try(I64, Str)
as_i64 = |v|
	match v {
		Number(n) => I64.from_str(n).map_err(|_| "expected an integer, got ${n}")
		_ => Err("expected an integer")
	}

list_of : JsonValue, Str, (JsonValue -> Try(a, Str)) -> Try(List(a), Str)
list_of = |v, what, decode|
	match v {
		Null => Ok([])
		Array(items) => items.map_try(decode).map_err(|e| "${what}: ${e}")
		_ => Err("${what}: expected an array")
	}

members_of : JsonValue, Str -> Try(List((Str, JsonValue)), Str)
members_of = |v, what|
	match v {
		Null => Ok([])
		Object(members) => Ok(members)
		_ => Err("${what}: expected an object")
	}

decode_dep : JsonValue -> Try(Rule.Dep, Str)
decode_dep = |v| {
	label = req_str(v, "label")?
	providers = list_of(opt_field(v, "providers"), "providers of ${label}", decode_provider)?
	Ok({ label, providers })
}

decode_provider : JsonValue -> Try(Rule.Provider, Str)
decode_provider = |v| {
	name = req_str(v, "name")?
	fields = list_of(opt_field(v, "fields"), "fields of ${name}", decode_field)?
	Ok({ name, fields })
}

decode_field : JsonValue -> Try(Rule.ProviderField, Str)
decode_field = |v| {
	key = req_str(v, "key")?
	value_doc = opt_field(v, "value")
	kind = req_str(value_doc, "type")?
	raw = opt_field(value_doc, "value")
	value =
		match kind {
			"string" => as_str(raw).map_ok(|s| String(s))
			"integer" => as_i64(raw).map_ok(|i| Integer(i))
			"boolean" =>
				match raw {
					Bool(b) => Ok(Boolean(b))
					_ => Err("expected a boolean")
				}
			"depset" => as_u64(raw).map_ok(|d| Depset(d))
			"string_list" => list_of(raw, "string_list", as_str).map_ok(|l| StringList(l))
			other => Err("unknown provider value type '${other}'")
		}
	value
		.map_ok(|val| { key, value: val })
		.map_err(|e| "provider field '${key}': ${e}")
}

strs : List(Str) -> JsonValue
strs = |items| Array(items.map(|s| String(s)))

ids : List(U64) -> JsonValue
ids = |items| Array(items.map(|n| Number(n.to_str())))

key_values : List({ key : Str, value : Str }) -> JsonValue
key_values = |items| Array(items.map(|kv| Object([("key", String(kv.key)), ("value", String(kv.value))])))

depset_json : Rule.DepsetDecl -> JsonValue
depset_json = |d|
	Object([("direct", ids(d.direct)), ("generated", strs(d.generated)), ("transitive", ids(d.transitive))])

action_json : Rule.Action -> JsonValue
action_json = |a|
	Object(
		with_exec(
			[
				("argv", strs(a.argv)),
				("env", key_values(a.env)),
				("input_depset", Number(a.input_depset.to_str())),
				("outputs", strs(a.outputs)),
				("platform_properties", key_values(a.platform_properties)),
				("toolchains", strs(a.toolchains)),
			],
			a.exec,
		),
	)

run_spec_json : Rule.RunSpec -> JsonValue
run_spec_json = |r|
	Object(
		with_exec(
			[
				("entrypoint", strs(r.entrypoint)),
				("pass_through_env", strs(r.pass_through_env)),
				("input_depset", Number(r.input_depset.to_str())),
				("toolchains", strs(r.toolchains)),
			],
			r.exec,
		),
	)

with_exec : List((Str, JsonValue)), Rule.Exec -> List((Str, JsonValue))
with_exec = |members, exec|
	match exec {
		Any => members
		Target => members.append(("exec", String("target")))
	}

provider_json : Rule.Provider -> JsonValue
provider_json = |p|
	Object([("name", String(p.name)), ("fields", Array(p.fields.map(field_json)))])

field_json : Rule.ProviderField -> JsonValue
field_json = |f| {
	(kind, value) =
		match f.value {
			String(s) => ("string", String(s))
			Integer(i) => ("integer", Number(i.to_str()))
			Boolean(b) => ("boolean", Bool(b))
			Depset(d) => ("depset", Number(d.to_str()))
			StringList(items) => ("string_list", strs(items))
		}
	Object([("key", String(f.key)), ("value", Object([("type", String(kind)), ("value", value)]))])
}

example_input : Str
example_input =
	\\{
	\\  "label": "//apps/regent:native",
	\\  "package": "apps/regent",
	\\  "name": "native",
	\\  "rule": "bun_compile",
	\\  "srcs": ["native/cli.ts"],
	\\  "src_artifact_ids": [12],
	\\  "deps": [
	\\    {"label": "//apps/regent:regent",
	\\     "providers": [{"name": "DefaultInfo",
	\\                    "fields": [{"key": "files", "value": {"type": "depset", "value": 3}},
	\\                               {"key": "n", "value": {"type": "integer", "value": -4}},
	\\                               {"key": "ok", "value": {"type": "boolean", "value": true}},
	\\                               {"key": "out", "value": {"type": "string", "value": "x"}},
	\\                               {"key": "outs", "value": {"type": "string_list", "value": ["a", "b"]}}]}]}
	\\  ],
	\\  "attrs": {"entry_point": "native/cli.ts", "paths": ["a", "b"], "n": 3, "flag": true, "x": null},
	\\  "externals": {"tool_macos_arm64": ".sindri/tools/tool_macos_arm64-afd61f2d3be7"},
	\\  "depset_files": {"3": ["libs/ts/result/package.json", "libs/ts/result/index.ts"]}
	\\}

expect
	match Rule.decode_input(example_input.to_utf8()) {
		Ok(input) =>
			(input.label == "//apps/regent:native")
				and (input.pkg == "apps/regent")
				and (input.srcs == ["native/cli.ts"])
				and (input.src_artifact_ids == [12])
				and (
					input.deps
						== [
							{
								label: "//apps/regent:regent",
								providers: [
									{
										name: "DefaultInfo",
										fields: [
											{ key: "files", value: Depset(3) },
											{ key: "n", value: Integer(-4) },
											{ key: "ok", value: Boolean(Bool.True) },
											{ key: "out", value: String("x") },
											{ key: "outs", value: StringList(["a", "b"]) },
										],
									},
								],
							},
						]
				)
				and (input.attrs.map(|a| a.key) == ["entry_point", "paths", "n", "flag", "x"])
				and (input.externals == [{ key: "tool_macos_arm64", value: ".sindri/tools/tool_macos_arm64-afd61f2d3be7" }])
				and (input.depset_files == [{ key: 3, value: ["libs/ts/result/package.json", "libs/ts/result/index.ts"] }])
		Err(_) => Bool.False
	}

expect
	match Rule.decode_input("{\"label\":\"//:a\",\"package\":\"\",\"name\":\"a\",\"rule\":\"genrule\"}".to_utf8()) {
		Ok(input) => input.srcs.is_empty() and input.deps.is_empty() and input.attrs.is_empty()
		Err(_) => Bool.False
	}

expect
	Rule.decode_input("{\"label\":\"//:a\",\"package\":\"\",\"name\":\"a\",\"rule\":\"x\",\"srcs\":[\"a\"],\"src_artifact_ids\":[]}".to_utf8()).is_err()

expect {
	out : Rule.Output
	out = {
		depsets: [{ direct: [12], generated: ["out/x.txt"], transitive: [3] }],
		actions: [
			{
				argv: ["/bin/sh", "-c", "echo \"hi\""],
				env: [{ key: "PATH", value: "/usr/bin:/bin" }],
				input_depset: 0,
				outputs: ["pkg/out.txt"],
				platform_properties: [],
				toolchains: ["bun", "zig"],
				exec: Any,
			},
		],
		run_spec: Some({ entrypoint: ["bun", "test"], pass_through_env: ["HOME"], input_depset: 0, toolchains: ["bun"], exec: Any }),
		providers: [{ name: "DefaultInfo", fields: [{ key: "files", value: Depset(0) }, { key: "outputs", value: StringList(["pkg/out.txt"]) }] }],
		externals: [],
	}
	Str.from_utf8(Rule.encode_output(out))
		== Ok(
			\\{"depsets":[{"direct":[12],"generated":["out/x.txt"],"transitive":[3]}],"actions":[{"argv":["/bin/sh","-c","echo \\"hi\\""],"env":[{"key":"PATH","value":"/usr/bin:/bin"}],"input_depset":0,"outputs":["pkg/out.txt"],"platform_properties":[],"toolchains":["bun","zig"]}],"run_spec":{"entrypoint":["bun","test"],"pass_through_env":["HOME"],"input_depset":0,"toolchains":["bun"]},"providers":[{"name":"DefaultInfo","fields":[{"key":"files","value":{"type":"depset","value":0}},{"key":"outputs","value":{"type":"string_list","value":["pkg/out.txt"]}}]}],"externals":[]}
		)
}

expect {
	action = { argv: ["zig", "build", "test"], env: [], input_depset: 0, outputs: [], platform_properties: [], toolchains: [], exec: Target }
	out : Rule.Output
	out = {
		depsets: [],
		actions: [action, { ..action, exec: Any }],
		run_spec: Some({ entrypoint: ["dist/app"], pass_through_env: [], input_depset: 0, toolchains: [], exec: Target }),
		providers: [],
		externals: [],
	}
	Str.from_utf8(Rule.encode_output(out))
		== Ok(
			\\{"depsets":[],"actions":[{"argv":["zig","build","test"],"env":[],"input_depset":0,"outputs":[],"platform_properties":[],"toolchains":[],"exec":"target"},{"argv":["zig","build","test"],"env":[],"input_depset":0,"outputs":[],"platform_properties":[],"toolchains":[]}],"run_spec":{"entrypoint":["dist/app"],"pass_through_env":[],"input_depset":0,"toolchains":[],"exec":"target"},"providers":[],"externals":[]}
		)
}

expect {
	rule = |input| Err("boom in ${input.label}")
	Str.from_utf8(Rule.run(example_input.to_utf8(), rule, [])) == Ok("{\"error\":\"boom in //apps/regent:native\"}")
}

expect {
	rule = |_| Err("unreachable")
	Str.from_utf8(Rule.run("{not json".to_utf8(), rule, [])).map_ok(|s| s.starts_with("{\"error\":\"invalid rule input: ")) == Ok(Bool.True)
}

expect {
	out = { depsets: [], actions: [], run_spec: None, providers: [{ name: "DefaultInfo", fields: [] }, { name: "TestInfo", fields: [] }], externals: [] }
	rule = |_| Ok(out)
	declared_ok = Rule.run(example_input.to_utf8(), rule, ["TestInfo", "DefaultInfo"]) == Rule.encode_output(out)
	undeclared = Str.from_utf8(Rule.run(example_input.to_utf8(), rule, ["DefaultInfo", "ExecutableInfo"]))
	declared_ok
		and undeclared == Ok("{\"error\":\"the result's providers differ from the rule's `declared_providers` (undeclared: [TestInfo], missing: [ExecutableInfo])\"}")
}

expect {
	out = { depsets: [], actions: [], run_spec: None, providers: [{ name: "DefaultInfo", fields: [] }, { name: "CheckInfo", fields: [] }, { name: "FixInfo", fields: [] }], externals: [] }
	rule = |_| Ok(out)
	error = |declared| Str.from_utf8(Rule.run(example_input.to_utf8(), rule, declared))
	(error(["DefaultInfo", "FixInfo", "CheckInfo"]) == Ok("{\"error\":\"a rule declares at most one built-in behaviour (TestInfo, CheckInfo, FixInfo, PublishInfo, ServeInfo); `declared_providers` has CheckInfo and FixInfo\"}"))
		and (Rule.check_behaviours(["TestInfo", "ServeInfo", "PublishInfo"]) == Err("a rule declares at most one built-in behaviour (TestInfo, CheckInfo, FixInfo, PublishInfo, ServeInfo); `declared_providers` has TestInfo, PublishInfo and ServeInfo"))
		and (Rule.check_behaviours(["DefaultInfo", "TestInfo", "ReleaseAssetInfo"]) == Ok({}))
}
