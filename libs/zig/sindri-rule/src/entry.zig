const std = @import("std");
const sindri_rule = @import("sindri_rule");
const rule = @import("rule");

const gpa = std.heap.wasm_allocator;

extern "sindri" fn rule_error(ptr: [*]const u8, len: usize) void;

fn crash(msg: []const u8) noreturn {
    rule_error(msg.ptr, msg.len);
    @trap();
}

pub const panic = std.debug.FullPanic(struct {
    fn f(msg: []const u8, _: ?usize) noreturn {
        crash(msg);
    }
}.f);

export fn sindri_alloc(len: usize) usize {
    const buf = gpa.alloc(u8, len) catch crash("out of memory");
    return @intFromPtr(buf.ptr);
}

export fn sindri_eval(ptr: usize, len: usize) u64 {
    const input = @as([*]const u8, @ptrFromInt(ptr))[0..len];
    var arena = std.heap.ArenaAllocator.init(gpa);
    const out = sindri_rule.run(arena.allocator(), input, rule) catch crash("out of memory");
    return (@as(u64, @intFromPtr(out.ptr)) << 32) | @as(u64, out.len);
}
