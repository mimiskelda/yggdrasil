const std = @import("std");
const Io = std.Io;

pub const workspace_filename = "WORKSPACE.kdl";
pub const build_filename = "BUILD.kdl";
pub const max_kdl_bytes = 16 * 1024 * 1024;

pub fn isCleanRelativePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

pub fn isWithinRoot(root_real: []const u8, real: []const u8) bool {
    if (std.mem.eql(u8, root_real, "/")) return real.len > 1 and real[0] == '/';
    return real.len > root_real.len + 1 and std.mem.startsWith(u8, real, root_real) and real[root_real.len] == '/';
}

pub fn lessThanStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub fn isExecutableMode(perms: Io.File.Permissions) bool {
    if (!Io.File.Permissions.has_executable_bit) return false;
    return (perms.toMode() & 0o111) != 0;
}

pub fn isBuildFile(path: []const u8) bool {
    return std.mem.eql(u8, path, build_filename) or std.mem.endsWith(u8, path, "/" ++ build_filename);
}

pub fn isNormalizedDir(dir: []const u8) bool {
    if (dir.len == 0) return true;
    if (dir[0] == '/' or dir[dir.len - 1] == '/') return false;
    var it = std.mem.splitScalar(u8, dir, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
        if (std.mem.findAny(u8, seg, ":\\") != null) return false;
    }
    return true;
}

pub fn containsStr(list: []const []const u8, s: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, s)) return true;
    return false;
}
