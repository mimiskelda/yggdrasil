const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

fn sum(a: i64, b: i64) i64 {
    return a + b;
}

fn line(buf: []u8) ![]const u8 {
    const pid_ok = if (build_options.libc) std.c.getpid() > 0 else true;
    return std.fmt.bufPrint(buf, "{s}-{s}{s}: 2 + 3 = {d}\n", .{ @tagName(builtin.cpu.arch), @tagName(builtin.os.tag), if (build_options.libc and pid_ok) " libc" else "", sum(2, 3) });
}

pub fn main(init: std.process.Init) !void {
    var buf: [128]u8 = undefined;
    const text = try line(&buf);
    try std.Io.File.stdout().writeStreamingAll(init.io, text);
}

test "adds and names the platform it was built for" {
    var buf: [128]u8 = undefined;
    const text = try line(&buf);
    try std.testing.expect(std.mem.endsWith(u8, text, ": 2 + 3 = 5\n"));
    try std.testing.expect(std.mem.startsWith(u8, text, @tagName(builtin.cpu.arch)));
}
