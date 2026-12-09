const std = @import("std");
const plugin_go = @import("plugin_go");

const gpa = std.heap.wasm_allocator;

extern "sindri" fn rule_error(ptr: [*]const u8, len: usize) void;

fn outOfMemory() noreturn {
    const message = "go plugin: out of memory";
    rule_error(message.ptr, message.len);
    @trap();
}

export fn sindri_alloc(len: i32) i32 {
    const buf = gpa.alloc(u8, @intCast(len)) catch outOfMemory();
    return @intCast(@intFromPtr(buf.ptr));
}

fn call(comptime f: fn (std.mem.Allocator, []const u8) std.mem.Allocator.Error![]const u8, ptr: i32, len: i32) i64 {
    const input = @as([*]const u8, @ptrFromInt(@as(usize, @intCast(ptr))))[0..@intCast(len)];
    const out = f(gpa, input) catch outOfMemory();
    return (@as(i64, @intCast(@intFromPtr(out.ptr))) << 32) | @as(i64, @intCast(out.len));
}

export fn sindri_plugin(ptr: i32, len: i32) i64 {
    return call(plugin_go.plugin, ptr, len);
}

export fn sindri_store(ptr: i32, len: i32) i64 {
    return call(plugin_go.store.respond, ptr, len);
}

export fn sindri_resolve(ptr: i32, len: i32) i64 {
    return call(plugin_go.resolve, ptr, len);
}

export fn sindri_affected(ptr: i32, len: i32) i64 {
    return call(plugin_go.affected.respond, ptr, len);
}
