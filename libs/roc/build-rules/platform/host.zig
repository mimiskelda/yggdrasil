const std = @import("std");

const RocList = extern struct {
    bytes: ?[*]u8,
    length: usize,
    capacity_or_alloc_ptr: usize,
};

const gpa = std.heap.wasm_allocator;

const header = 16;
const Block = []align(16) u8;

fn allocBlock(size: usize) ?[*]u8 {
    const total = std.math.add(usize, size, header) catch return null;
    const buf: Block = gpa.alignedAlloc(u8, .@"16", total) catch return null;
    std.mem.writeInt(usize, buf[0..@sizeOf(usize)], total, .little);
    return buf.ptr + header;
}

fn blockSize(data: [*]u8) usize {
    const base: [*]align(16) u8 = @alignCast(data - header);
    return std.mem.readInt(usize, base[0..@sizeOf(usize)], .little) - header;
}

fn freeBlock(data: [*]u8) void {
    const base: [*]align(16) u8 = @alignCast(data - header);
    const total = std.mem.readInt(usize, base[0..@sizeOf(usize)], .little);
    gpa.free(base[0..total]);
}

extern "sindri" fn rule_error(ptr: [*]const u8, len: usize) void;

fn crash(bytes: [*]const u8, len: usize) noreturn {
    rule_error(bytes, len);
    @trap();
}

export fn roc_alloc(length: usize, alignment: usize) callconv(.c) *anyopaque {
    _ = alignment;
    return @ptrCast(allocBlock(length) orelse @trap());
}

export fn roc_realloc(ptr: *anyopaque, new_length: usize, alignment: usize) callconv(.c) *anyopaque {
    _ = alignment;
    const old: [*]u8 = @ptrCast(ptr);
    const new = allocBlock(new_length) orelse @trap();
    const n = @min(blockSize(old), new_length);
    @memcpy(new[0..n], old[0..n]);
    freeBlock(old);
    return @ptrCast(new);
}

export fn roc_dealloc(ptr: *anyopaque, alignment: usize) callconv(.c) void {
    _ = alignment;
    freeBlock(@ptrCast(ptr));
}

export fn roc_dbg(bytes: [*]const u8, len: usize) callconv(.c) void {
    _ = bytes;
    _ = len;
}

export fn roc_expect_failed(bytes: [*]const u8, len: usize) callconv(.c) void {
    _ = bytes;
    _ = len;
}

export fn roc_crashed(bytes: [*]const u8, len: usize) callconv(.c) void {
    crash(bytes, len);
}

pub const panic = std.debug.FullPanic(struct {
    fn f(msg: []const u8, _: ?usize) noreturn {
        crash(msg.ptr, msg.len);
    }
}.f);

extern fn sindri_rule(input: RocList) callconv(.c) RocList;

export fn sindri_alloc(len: usize) usize {
    const data = allocBlock(len) orelse @trap();
    std.mem.writeInt(usize, (data - @sizeOf(usize))[0..@sizeOf(usize)], 0, .little);
    return @intFromPtr(data);
}

export fn sindri_eval(ptr: usize, len: usize) u64 {
    const data: [*]u8 = @ptrFromInt(ptr);
    const input: RocList = .{ .bytes = data, .length = len, .capacity_or_alloc_ptr = len << 1 };
    const out = sindri_rule(input);
    freeBlock(data);
    const out_ptr: u64 = if (out.bytes) |b| @intFromPtr(b) else 0;
    return (out_ptr << 32) | @as(u64, out.length);
}
