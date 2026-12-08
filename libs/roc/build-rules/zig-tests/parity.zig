const std = @import("std");
const sr = @import("sindri_rule");
const rule = @import("rule");
const options = @import("options");

test "every parity fixture gives the Roc rule's recorded output byte for byte" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var dir = std.Io.Dir.cwd().openDir(io, options.fixtures, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var checked: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const input = try dir.readFileAlloc(io, entry.name, a, .limited(1 << 20));
        const golden = try std.fmt.allocPrint(a, "{s}.out", .{entry.name[0 .. entry.name.len - ".json".len]});
        const want = try dir.readFileAlloc(io, golden, a, .limited(1 << 20));
        const got = try sr.run(a, input, rule);
        std.testing.expectEqualStrings(want, got) catch |err| {
            std.debug.print("{s}/{s}\n", .{ options.fixtures, entry.name });
            return err;
        };
        checked += 1;
    }
    try std.testing.expect(checked > 0);
}
