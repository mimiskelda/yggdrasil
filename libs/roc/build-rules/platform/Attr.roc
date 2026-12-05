import JsonValue
import Rule exposing [Input]

Attr :: [].{

	get : Input, Str -> Try(JsonValue, [Absent])
	get = |input, key|
		input.attrs.find_first(|a| a.key == key)
			.map_ok(|a| a.value)
			.map_err(|_| Absent)

	string : Input, Str -> Try(Str, [Absent])
	string = |input, key|
		match Attr.get(input, key) {
			Ok(String(s)) => Ok(s)
			Ok(Array([String(s)])) => Ok(s)
			_ => Err(Absent)
		}

	string_or : Input, Str, Str -> Str
	string_or = |input, key, default| Attr.string(input, key).ok_or(default)

	required_string : Input, Str -> Try(Str, Str)
	required_string = |input, key|
		Attr.string(input, key).map_err(|_| "missing required string attribute '${key}'")

	strict_string : Input, Str -> Try(Str, [Absent, NotAString])
	strict_string = |input, key|
		match Attr.get(input, key) {
			Ok(String(s)) => Ok(s)
			Ok(_) => Err(NotAString)
			Err(_) => Err(Absent)
		}

	string_list : Input, Str -> Try(List(Str), Str)
	string_list = |input, key|
		match Attr.get(input, key) {
			Err(_) => Err("missing required attribute '${key}'")
			Ok(value) => raw_strings(value).map_err(|_| invalid_list(key))
		}

	optional_string_list : Input, Str -> Try(List(Str), Str)
	optional_string_list = |input, key|
		match Attr.get(input, key) {
			Err(_) => Ok([])
			Ok(value) => raw_strings(value).map_err(|_| invalid_list(key))
		}

	bool_or : Input, Str, Bool -> Try(Bool, Str)
	bool_or = |input, key, default|
		match Attr.get(input, key) {
			Err(_) => Ok(default)
			Ok(Bool(b)) => Ok(b)
			Ok(_) => Err("attribute '${key}' must be a boolean")
		}

	reject : Input, Str, Str -> Try({}, Str)
	reject = |input, key, message|
		match Attr.get(input, key) {
			Ok(_) => Err(message)
			Err(_) => Ok({})
		}

	check_moved : Input, Str -> Try({}, Str)
	check_moved = |input, check_rule| Attr.reject(input, "check", "attribute 'check' is gone: use the `${check_rule}` rule for the check")

	always_checks : Input, Str -> Try({}, Str)
	always_checks = |input, rule| Attr.reject(input, "check", "`${rule}` always checks; remove `check`")
}

invalid_list : Str -> Str
invalid_list = |key| "attribute '${key}' must be a string or a list of strings"

raw_strings : JsonValue -> Try(List(Str), {})
raw_strings = |value|
	match value {
		String(s) => Ok([s])
		Array(items) =>
			items.map_try(
				|item|
					match item {
						String(s) => Ok(s)
						_ => Err({})
					},
			)
		_ => Err({})
	}

sample : Input
sample = Rule.with_attrs(
	Rule.blank_input,
	[
		("s", String("one")),
		("single", Array([String("only")])),
		("pair", Array([String("a"), String("b")])),
		("empty", Array([])),
		("num", Number("3")),
		("nul", Null),
		("flag", Bool(Bool.True)),
		("mixed", Array([String("a"), Number("1")])),
		("nested", Array([Array([String("a")])])),
		("dup", String("first")),
		("dup", String("second")),
		("pass_through_env_a", String("a")),
		("pass_through_env_b", String("b")),
	],
)

keys : List(Str)
keys = ["s", "single", "pair", "empty", "num", "nul", "flag", "mixed", "nested", "dup", "pass_through_env_b", "pass_through_env", "missing"]

invalid = |key| Err("attribute '${key}' must be a string or a list of strings")

expect
	keys.map(|key| Attr.string(sample, key))
		== [Ok("one"), Ok("only"), Err(Absent), Err(Absent), Err(Absent), Err(Absent), Err(Absent), Err(Absent), Err(Absent), Ok("first"), Ok("b"), Err(Absent), Err(Absent)]

expect
	keys.map(|key| Attr.strict_string(sample, key))
		== [Ok("one"), Err(NotAString), Err(NotAString), Err(NotAString), Err(NotAString), Err(NotAString), Err(NotAString), Err(NotAString), Err(NotAString), Ok("first"), Ok("b"), Err(Absent), Err(Absent)]

expect
	keys.map(|key| Attr.string_list(sample, key))
		== [
			Ok(["one"]),
			Ok(["only"]),
			Ok(["a", "b"]),
			Ok([]),
			invalid("num"),
			invalid("nul"),
			invalid("flag"),
			invalid("mixed"),
			invalid("nested"),
			Ok(["first"]),
			Ok(["b"]),
			Err("missing required attribute 'pass_through_env'"),
			Err("missing required attribute 'missing'"),
		]

expect
	(Attr.optional_string_list(sample, "missing") == Ok([]))
		and (Attr.optional_string_list(sample, "pair") == Ok(["a", "b"]))
		and (Attr.optional_string_list(sample, "mixed") == invalid("mixed"))
		and (["missing", "pair", "single"].map(|key| Attr.string_or(sample, key, "dflt")) == ["dflt", "dflt", "only"])
		and (Attr.required_string(sample, "single") == Ok("only"))
		and (Attr.required_string(sample, "pair") == Err("missing required string attribute 'pair'"))
		and (Attr.get(sample, "dup") == Ok(String("first")))
		and (Attr.get(sample, "missing") == Err(Absent))

expect
	(Attr.bool_or(sample, "flag", Bool.False) == Ok(Bool.True))
		and (Attr.bool_or(sample, "missing", Bool.True) == Ok(Bool.True))
		and (Attr.bool_or(sample, "s", Bool.False) == Err("attribute 's' must be a boolean"))

expect
	match Rule.decode_input("{\"label\":\"//:a\",\"package\":\"p\",\"name\":\"a\",\"rule\":\"genrule\",\"attrs\":{\"out\":\"o\",\"outs\":[\"x\"],\"cmd\":\"c\"}}".to_utf8()) {
		Ok(input) => ["outs", "out", "ou", "outsx", "cmd"].map(|key| Attr.string(input, key)) == [Ok("x"), Ok("o"), Err(Absent), Err(Absent), Ok("c")]
		Err(_) => Bool.False
	}

expect
	(Attr.reject(sample, "nul", "set") == Err("set"))
		and (Attr.reject(sample, "missing", "set") == Ok({}))
		and (Attr.check_moved(Rule.with_attrs(Rule.blank_input, [("check", Bool(Bool.False))]), "zig_fmt_check") == Err("attribute 'check' is gone: use the `zig_fmt_check` rule for the check"))
		and (Attr.always_checks(Rule.with_attrs(Rule.blank_input, [("check", Bool(Bool.True))]), "zig_fmt_check") == Err("`zig_fmt_check` always checks; remove `check`"))
		and (Attr.always_checks(sample, "zig_fmt_check") == Ok({}))
