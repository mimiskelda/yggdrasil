const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidInput, OutOfMemory };

pub const Entry = struct {
    path: []const u8,
    sha256: []const u8,
    executable: bool = false,
};

pub fn onlyLockfile(comptime Lockfile: type, a: Allocator, name: []const u8, lockfiles: []const Lockfile, message: *[]const u8) Error!Lockfile {
    if (lockfiles.len == 1) return lockfiles[0];
    var paths: std.ArrayList(u8) = .empty;
    for (lockfiles, 0..) |l, i| {
        if (i > 0) try paths.appendSlice(a, ", ");
        try paths.appendSlice(a, l.path);
    }
    message.* = try std.fmt.allocPrint(a, "store \"{s}\" takes exactly one lock file and was given {d}{s}{s}", .{ name, lockfiles.len, if (lockfiles.len == 0) "" else ": ", paths.items });
    return error.InvalidInput;
}

pub fn entryLessThan(_: void, x: Entry, y: Entry) bool {
    return std.mem.lessThan(u8, x.path, y.path);
}

pub fn hash1(a: Allocator, files: []Entry) Allocator.Error![]const u8 {
    std.mem.sort(Entry, files, {}, entryLessThan);
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    for (files) |f| {
        sha.update(f.sha256);
        sha.update("  ");
        sha.update(f.path);
        sha.update("\n");
    }
    const digest = sha.finalResult();
    const encoder = std.base64.standard.Encoder;
    const out = try a.alloc(u8, 3 + encoder.calcSize(digest.len));
    @memcpy(out[0..3], "h1:");
    _ = encoder.encode(out[3..], &digest);
    return out;
}
