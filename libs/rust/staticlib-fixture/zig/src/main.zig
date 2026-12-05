const std = @import("std");

const ok: c_int = 0;
const invalid_input: c_int = 1;
const panicked: c_int = 2;

extern fn fixture_sum_json(json: [*]const u8, len: usize, out: *i64) c_int;
extern fn fixture_panic() c_int;
extern fn fixture_twice_in_c(x: i64) i64;

fn sumJson(json: []const u8) error{ InvalidInput, Panicked }!i64 {
    var sum: i64 = undefined;
    return switch (fixture_sum_json(json.ptr, json.len, &sum)) {
        ok => sum,
        invalid_input => error.InvalidInput,
        else => error.Panicked,
    };
}

pub fn main() u8 {
    const sum = sumJson("[1, 2, 39]") catch return 1;
    return if (sum == 42 and fixture_twice_in_c(21) == 42) 0 else 1;
}

test "sums a JSON array of integers in Rust" {
    try std.testing.expectEqual(@as(i64, 42), try sumJson("[1, 2, 39]"));
    try std.testing.expectEqual(@as(i64, 0), try sumJson("[]"));
}

test "reports invalid JSON and overflow as an error code" {
    try std.testing.expectError(error.InvalidInput, sumJson("[1, \"two\"]"));
    try std.testing.expectError(error.InvalidInput, sumJson("[9223372036854775807, 1]"));
}

test "calls the C object the build script archived and indexed with ranlib" {
    try std.testing.expectEqual(@as(i64, 42), fixture_twice_in_c(21));
}

test "a Rust panic comes back as an error code" {
    try std.testing.expectEqual(panicked, fixture_panic());
}
