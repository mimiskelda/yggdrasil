JsonValue := [
	Null,
	Bool(Bool),
	Number(Str),
	String(Str),
	Array(List(JsonValue)),
	Object(List((Str, JsonValue))),
].{
	is_eq : _

	field : JsonValue, Str -> Try(JsonValue, [Absent])
	field = |value, key|
		match value {
			Object(members) =>
				members.find_first(|(k, _)| k == key)
					.map_ok(|(_, v)| v)
					.map_err(|_| Absent)
			_ => Err(Absent)
		}

	parse : List(U8) -> Try(JsonValue, Str)
	parse = |bytes| {
		(value, end) = parse_value(bytes, skip_ws(bytes, 0))?
		rest = skip_ws(bytes, end)
		if rest == bytes.len() {
			Ok(value)
		} else {
			Err("unexpected trailing characters at byte ${rest.to_str()}")
		}
	}

	encode : JsonValue -> List(U8)
	encode = |value| encode_into(List.with_capacity(1024), value)
}

is_ws : U8 -> Bool
is_ws = |b| b == ' ' or b == '\n' or b == '\r' or b == '\t'

skip_ws : List(U8), U64 -> U64
skip_ws = |bytes, pos|
	match bytes.get(pos) {
		Ok(b) if is_ws(b) => skip_ws(bytes, pos + 1)
		_ => pos
	}

at : U64 -> Str
at = |pos| " at byte ${pos.to_str()}"

parse_value : List(U8), U64 -> Try((JsonValue, U64), Str)
parse_value = |bytes, pos|
	match bytes.get(pos) {
		Err(_) => Err("unexpected end of JSON input")
		Ok(b) =>
			if b == '{' {
				parse_object(bytes, skip_ws(bytes, pos + 1), [])
			} else if b == '[' {
				parse_array(bytes, skip_ws(bytes, pos + 1))
			} else if b == '"' {
				(s, next) = parse_string(bytes, pos + 1)?
				Ok((String(s), next))
			} else if b == 't' {
				literal(bytes, pos, "true", Bool(Bool.True))
			} else if b == 'f' {
				literal(bytes, pos, "false", Bool(Bool.False))
			} else if b == 'n' {
				literal(bytes, pos, "null", Null)
			} else if b == '-' or is_digit(b) {
				parse_number(bytes, pos)
			} else {
				Err("unexpected character${at(pos)}")
			}
	}

literal : List(U8), U64, Str, JsonValue -> Try((JsonValue, U64), Str)
literal = |bytes, pos, text, value| {
	expected = text.to_utf8()
	len = expected.len()
	if bytes.sublist({ start: pos, len }) == expected {
		Ok((value, pos + len))
	} else {
		Err("invalid literal${at(pos)}")
	}
}

parse_array : List(U8), U64 -> Try((JsonValue, U64), Str)
parse_array = |bytes, pos|
	match bytes.get(pos) {
		Ok(']') => Ok((Array([]), pos + 1))
		_ => parse_array_items(bytes, pos, [])
	}

parse_array_items : List(U8), U64, List(JsonValue) -> Try((JsonValue, U64), Str)
parse_array_items = |bytes, pos, acc| {
	(item, after_item) = parse_value(bytes, pos)?
	items = acc.append(item)
	next = skip_ws(bytes, after_item)
	match bytes.get(next) {
		Ok(',') => parse_array_items(bytes, skip_ws(bytes, next + 1), items)
		Ok(']') => Ok((Array(items), next + 1))
		_ => Err("expected ',' or ']'${at(next)}")
	}
}

parse_object : List(U8), U64, List((Str, JsonValue)) -> Try((JsonValue, U64), Str)
parse_object = |bytes, pos, acc|
	match bytes.get(pos) {
		Ok('}') if acc.is_empty() => Ok((Object([]), pos + 1))
		Ok('"') => {
			(key, after_key) = parse_string(bytes, pos + 1)?
			colon = skip_ws(bytes, after_key)
			match bytes.get(colon) {
				Ok(':') => {
					(value, after_value) = parse_value(bytes, skip_ws(bytes, colon + 1))?
					members = acc.append((key, value))
					next = skip_ws(bytes, after_value)
					match bytes.get(next) {
						Ok(',') => parse_object(bytes, skip_ws(bytes, next + 1), members)
						Ok('}') => Ok((Object(members), next + 1))
						_ => Err("expected ',' or '}'${at(next)}")
					}
				}
				_ => Err("expected ':'${at(colon)}")
			}
		}
		_ => Err("expected object key${at(pos)}")
	}

is_digit : U8 -> Bool
is_digit = |b| b >= '0' and b <= '9'

skip_digits : List(U8), U64 -> U64
skip_digits = |bytes, pos|
	match bytes.get(pos) {
		Ok(b) if is_digit(b) => skip_digits(bytes, pos + 1)
		_ => pos
	}

parse_number : List(U8), U64 -> Try((JsonValue, U64), Str)
parse_number = |bytes, start| {
	invalid = Err("invalid number${at(start)}")
	after_sign = if (bytes.get(start) == Ok('-')) start + 1 else start
	int_end =
		match bytes.get(after_sign) {
			Ok('0') => after_sign + 1
			Ok(b) if is_digit(b) => skip_digits(bytes, after_sign)
			_ => after_sign
		}
	if int_end == after_sign {
		invalid
	} else {
		match number_fraction(bytes, int_end) {
			Err(_) => invalid
			Ok(frac_end) =>
				match number_exponent(bytes, frac_end) {
					Err(_) => invalid
					Ok(num_end) => {
						text = utf8(bytes.sublist({ start, len: num_end - start }))?
						Ok((Number(text), num_end))
					}
				}
		}
	}
}

number_fraction : List(U8), U64 -> Try(U64, {})
number_fraction = |bytes, pos|
	if bytes.get(pos) == Ok('.') {
		digits_end = skip_digits(bytes, pos + 1)
		if (digits_end == pos + 1) Err({}) else Ok(digits_end)
	} else {
		Ok(pos)
	}

number_exponent : List(U8), U64 -> Try(U64, {})
number_exponent = |bytes, pos|
	match bytes.get(pos) {
		Ok(e) if e == 'e' or e == 'E' => {
			digits_start =
				match bytes.get(pos + 1) {
					Ok(s) if s == '+' or s == '-' => pos + 2
					_ => pos + 1
				}
			digits_end = skip_digits(bytes, digits_start)
			if (digits_end == digits_start) Err({}) else Ok(digits_end)
		}
		_ => Ok(pos)
	}

utf8 : List(U8) -> Try(Str, Str)
utf8 = |bytes| Str.from_utf8(bytes).map_err(|_| "invalid UTF-8 in JSON string")

parse_string : List(U8), U64 -> Try((Str, U64), Str)
parse_string = |bytes, pos| parse_string_chunks(bytes, pos, pos, [])

parse_string_chunks : List(U8), U64, U64, List(U8) -> Try((Str, U64), Str)
parse_string_chunks = |bytes, run_start, pos, buf|
	match bytes.get(pos) {
		Err(_) => Err("unterminated string")
		Ok(b) =>
			if b == '"' {
				chunk = bytes.sublist({ start: run_start, len: pos - run_start })
				s = utf8(buf.concat(chunk))?
				Ok((s, pos + 1))
			} else if b == '\\' {
				chunk = bytes.sublist({ start: run_start, len: pos - run_start })
				(decoded, next) = parse_escape(bytes, pos + 1)?
				parse_string_chunks(bytes, next, next, buf.concat(chunk).concat(decoded))
			} else if b < 0x20 {
				Err("unescaped control character in string${at(pos)}")
			} else {
				parse_string_chunks(bytes, run_start, pos + 1, buf)
			}
	}

parse_escape : List(U8), U64 -> Try((List(U8), U64), Str)
parse_escape = |bytes, pos|
	match bytes.get(pos) {
		Ok('"') => Ok((['"'], pos + 1))
		Ok('\\') => Ok((['\\'], pos + 1))
		Ok('/') => Ok((['/'], pos + 1))
		Ok('b') => Ok(([0x08], pos + 1))
		Ok('f') => Ok(([0x0C], pos + 1))
		Ok('n') => Ok(([0x0A], pos + 1))
		Ok('r') => Ok(([0x0D], pos + 1))
		Ok('t') => Ok(([0x09], pos + 1))
		Ok('u') => {
			unit = hex4(bytes, pos + 1)?
			if unit >= 0xD800 and unit <= 0xDBFF {
				if bytes.sublist({ start: pos + 5, len: 2 }) == ['\\', 'u'] {
					low = hex4(bytes, pos + 7)?
					if low >= 0xDC00 and low <= 0xDFFF {
						cp = 0x10000 + (unit - 0xD800).shl_wrap(10) + (low - 0xDC00)
						Ok((encode_code_point(cp), pos + 11))
					} else {
						Err("invalid low surrogate${at(pos)}")
					}
				} else {
					Err("unpaired surrogate${at(pos)}")
				}
			} else if unit >= 0xDC00 and unit <= 0xDFFF {
				Err("unpaired surrogate${at(pos)}")
			} else {
				Ok((encode_code_point(unit), pos + 5))
			}
		}
		_ => Err("invalid escape sequence${at(pos)}")
	}

hex4 : List(U8), U64 -> Try(U32, Str)
hex4 = |bytes, pos| {
	folded = bytes.sublist({ start: pos, len: 4 }).fold_try(
		(0.U32, 0.U8),
		|(acc, n), b| {
			d = hex_digit(b)?
			Ok((acc * 16 + d, n + 1))
		},
	)
	match folded {
		Ok((v, 4)) => Ok(v)
		_ => Err("invalid \\u escape${at(pos)}")
	}
}

hex_digit : U8 -> Try(U32, {})
hex_digit = |b|
	if is_digit(b) {
		Ok((b - '0').to_u32())
	} else if b >= 'a' and b <= 'f' {
		Ok((b - 'a' + 10).to_u32())
	} else if b >= 'A' and b <= 'F' {
		Ok((b - 'A' + 10).to_u32())
	} else {
		Err({})
	}

encode_code_point : U32 -> List(U8)
encode_code_point = |cp| {
	byte = |v| v.bitwise_and(0xFF).to_u8_wrap()
	cont = |v| byte(v.bitwise_and(0x3F).bitwise_or(0x80))
	if cp < 0x80 {
		[byte(cp)]
	} else if cp < 0x800 {
		[byte(cp.shr_zf_wrap(6).bitwise_or(0xC0)), cont(cp)]
	} else if cp < 0x10000 {
		[byte(cp.shr_zf_wrap(12).bitwise_or(0xE0)), cont(cp.shr_zf_wrap(6)), cont(cp)]
	} else {
		[
			byte(cp.shr_zf_wrap(18).bitwise_or(0xF0)),
			cont(cp.shr_zf_wrap(12)),
			cont(cp.shr_zf_wrap(6)),
			cont(cp),
		]
	}
}

encode_into : List(U8), JsonValue -> List(U8)
encode_into = |buf, value|
	match value {
		Null => buf.concat("null".to_utf8())
		Bool(b) => buf.concat((if (b) "true" else "false").to_utf8())
		Number(text) => buf.concat(text.to_utf8())
		String(s) => encode_string(buf, s)
		Array(items) =>
			items
				.fold_with_index(
					buf.append('['),
					|acc, item, i| {
						sep = if (i == 0) acc else acc.append(',')
						encode_into(sep, item)
					},
				)
				.append(']')
		Object(members) =>
			members
				.fold_with_index(
					buf.append('{'),
					|acc, (k, v), i| {
						sep = if (i == 0) acc else acc.append(',')
						encode_into(encode_string(sep, k).append(':'), v)
					},
				)
				.append('}')
	}

encode_string : List(U8), Str -> List(U8)
encode_string = |buf, s|
	s.to_utf8().fold(buf.append('"'), |acc, b| escape_byte(acc, b)).append('"')

escape_byte : List(U8), U8 -> List(U8)
escape_byte = |acc, b|
	if b == '"' {
		acc.concat(['\\', '"'])
	} else if b == '\\' {
		acc.concat(['\\', '\\'])
	} else if b == 0x0A {
		acc.concat(['\\', 'n'])
	} else if b == 0x0D {
		acc.concat(['\\', 'r'])
	} else if b == 0x09 {
		acc.concat(['\\', 't'])
	} else if b == 0x08 {
		acc.concat(['\\', 'b'])
	} else if b == 0x0C {
		acc.concat(['\\', 'f'])
	} else if b < 0x20 {
		hex = |n| if (n < 10) '0' + n else 'a' + n - 10
		acc.concat(['\\', 'u', '0', '0', hex(b.shr_zf_wrap(4)), hex(b.bitwise_and(0x0F))])
	} else {
		acc.append(b)
	}

parse_str : Str -> Try(JsonValue, Str)
parse_str = |s| JsonValue.parse(s.to_utf8())

encode_str : JsonValue -> Str
encode_str = |v| Str.from_utf8(JsonValue.encode(v)).ok_or("<invalid utf8>")

expect
	parse_str(" { \"a\" : [1, -2.5e+3, true, false, null], \"b\": {} , \"c\": [] } ")
		== Ok(
			Object([
				("a", Array([Number("1"), Number("-2.5e+3"), Bool(Bool.True), Bool(Bool.False), Null])),
				("b", Object([])),
				("c", Array([])),
			]),
		)

expect
	parse_str("[18446744073709551615]") == Ok(Array([Number("18446744073709551615")]))

expect
	parse_str("\"q\\\" b\\\\ s\\/ n\\n t\\t u\\u00e9 \\ud83d\\ude00\"")
		== Ok(String("q\" b\\ s/ n\n t\t u\u(e9) \u(1F600)"))

expect
	parse_str("\"h\u(e9)llo \u(1F600)\"") == Ok(String("h\u(e9)llo \u(1F600)"))

expect
	encode_str(String("a\"b\\c\nd\u(01)e\u(e9)")) == "\"a\\\"b\\\\c\\nd\\u0001e\u(e9)\""

expect {
	doc = Object([
		("label", String("//apps/x:y")),
		("ids", Array([Number("12"), Number("0")])),
		("nested", Array([Array([]), Object([("k", Null)])])),
		("ctrl", String("tab\there\r\n\u(1F)")),
		("flag", Bool(Bool.True)),
	])
	JsonValue.parse(JsonValue.encode(doc)) == Ok(doc)
}

expect
	encode_str(Object([("a", Array([Number("1"), Null])), ("b", Bool(Bool.False))])) == "{\"a\":[1,null],\"b\":false}"

expect
	["{\"a\": 1,}", "[1 2]", "01", "1.", "1e", "-", "\"unterminated", "\"bad \\x escape\"", "\"lone \\ud800 surrogate\"", "\"\\ud800\\u0041\"", "\"\\u12\"", "\"tab\there\"", "[] []", "tru", "{1: 2}", ""]
		.keep_if(|text| parse_str(text).is_ok())
		== []

expect {
	doc = Object([("0123456789abcdef_a", Number("1")), ("0123456789abcdef_b", Number("2")), ("0123456789abcdef_a", Number("3"))])
	(JsonValue.field(doc, "0123456789abcdef_b") == Ok(Number("2")))
		and (JsonValue.field(doc, "0123456789abcdef_a") == Ok(Number("1")))
		and (JsonValue.field(doc, "0123456789abcdef") == Err(Absent))
		and (JsonValue.field(Array([]), "a") == Err(Absent))
}
