const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Handler = fn (Allocator, []const u8) Allocator.Error![]const u8;

const gpa = std.heap.wasm_allocator;

extern "sindri" fn rule_error(ptr: [*]const u8, len: usize) void;

pub fn crash(message: []const u8) noreturn {
    rule_error(message.ptr, message.len);
    @trap();
}

pub const panic = std.debug.FullPanic(struct {
    fn f(message: []const u8, _: ?usize) noreturn {
        crash(message);
    }
}.f);

pub fn pack(out: []const u8) u64 {
    return (@as(u64, @intFromPtr(out.ptr)) << 32) | @as(u64, out.len);
}

pub fn exportPlugin(comptime name: []const u8, comptime handlers: anytype) void {
    const oom = name ++ ": out of memory";
    const Alloc = struct {
        fn alloc(len: usize) callconv(.c) usize {
            const buf = gpa.alloc(u8, len) catch crash(oom);
            return @intFromPtr(buf.ptr);
        }
    };
    @export(&Alloc.alloc, .{ .name = "sindri_alloc" });
    inline for (comptime std.meta.fieldNames(@TypeOf(handlers))) |field| {
        const handler: Handler = @field(handlers, field);
        const Call = struct {
            fn call(ptr: usize, len: usize) callconv(.c) u64 {
                const input = @as([*]const u8, @ptrFromInt(ptr))[0..len];
                const out = handler(gpa, input) catch crash(oom);
                return pack(out);
            }
        };
        @export(&Call.call, .{ .name = "sindri_" ++ field });
    }
}
