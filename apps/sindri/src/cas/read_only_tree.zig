const std = @import("std");
const Io = std.Io;

pub fn seal(io: Io, dir: Io.Dir, dest_rel: []const u8, marker_rel: []const u8) !void {
    if (!Io.File.Permissions.has_executable_bit) return;
    try dir.setFilePermissions(io, dest_rel, Io.File.Permissions.fromMode(0o555), .{});
    try dir.setFilePermissions(io, marker_rel, Io.File.Permissions.fromMode(0o444), .{});
}

pub fn makeChildrenReadOnly(io: Io, dir: Io.Dir) !void {
    if (!Io.File.Permissions.has_executable_bit) return;
    var it = dir.iterate();
    while (try it.next(io)) |entry| switch (entry.kind) {
        .directory => {
            var sub = try dir.openDir(io, entry.name, .{ .iterate = true });
            defer sub.close(io);
            try makeChildrenReadOnly(io, sub);
            try sub.setPermissions(io, Io.File.Permissions.fromMode(0o555));
        },
        .file => {
            const st = try dir.statFile(io, entry.name, .{});
            const mode: std.posix.mode_t = if (st.permissions.toMode() & 0o111 != 0) 0o555 else 0o444;
            try dir.setFilePermissions(io, entry.name, Io.File.Permissions.fromMode(mode), .{});
        },
        else => {},
    };
}

pub fn deleteTreeForce(io: Io, ws_dir: Io.Dir, rel: []const u8) void {
    ws_dir.deleteTree(io, rel) catch {
        if (Io.File.Permissions.has_executable_bit)
            ws_dir.setFilePermissions(io, rel, Io.File.Permissions.fromMode(0o755), .{}) catch {};
        if (ws_dir.openDir(io, rel, .{ .iterate = true })) |d_val| {
            var d = d_val;
            makeWritableRecursive(io, d);
            d.close(io);
        } else |_| {}
        ws_dir.deleteTree(io, rel) catch {};
    };
}

fn makeWritableRecursive(io: Io, dir: Io.Dir) void {
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .directory) {
            if (Io.File.Permissions.has_executable_bit)
                dir.setFilePermissions(io, entry.name, Io.File.Permissions.fromMode(0o755), .{}) catch {};
            if (dir.openDir(io, entry.name, .{ .iterate = true })) |sub_val| {
                var sub = sub_val;
                makeWritableRecursive(io, sub);
                sub.close(io);
            } else |_| {}
        }
    }
}
