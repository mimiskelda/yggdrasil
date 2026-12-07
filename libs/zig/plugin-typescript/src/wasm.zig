const std = @import("std");
const resolver = @import("plugin_typescript");

const gpa = std.heap.wasm_allocator;

extern "sindri" fn rule_error(ptr: [*]const u8, len: usize) void;

fn outOfMemory() noreturn {
    const message = "typescript resolver: out of memory";
    rule_error(message.ptr, message.len);
    @trap();
}

export fn sindri_alloc(len: i32) i32 {
    const buf = gpa.alloc(u8, @intCast(len)) catch outOfMemory();
    return @intCast(@intFromPtr(buf.ptr));
}

export fn sindri_resolve(ptr: i32, len: i32) i64 {
    const input = @as([*]const u8, @ptrFromInt(@as(usize, @intCast(ptr))))[0..@intCast(len)];
    const out = resolver.respond(gpa, input) catch outOfMemory();
    return (@as(i64, @intCast(@intFromPtr(out.ptr))) << 32) | @as(i64, @intCast(out.len));
}
