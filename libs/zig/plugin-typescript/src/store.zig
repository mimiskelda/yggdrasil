const std = @import("std");
const Allocator = std.mem.Allocator;
const bun_lock = @import("bun_lock.zig");

pub const protocol_version = 3;

const Lockfile = struct {
    path: []const u8,
    contents: []const u8,
};

const Platform = struct {
    os: []const u8,
    arch: []const u8,
};

const Request = struct {
    protocol: i64,
    request: []const u8,
    store: []const u8 = "",
    lockfiles: []const Lockfile,
    platform: Platform,
    round: i64 = 0,
};

pub const Archive = struct {
    url: []const u8,
    integrity: []const u8,
    format: []const u8 = "tar_gz",
    strip_components: u32 = 1,
    normalize: bool = true,
    dest: []const u8,
};

const Error = error{ InvalidInput, OutOfMemory };

pub fn respond(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    var message: []const u8 = "";
    return reply(a, input, &message) catch |err| switch (err) {
        error.InvalidInput => failure(a, message),
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn reply(a: Allocator, input: []const u8, message: *[]const u8) Error![]const u8 {
    const request = std.json.parseFromSliceLeaky(Request, a, input, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(a, message, "malformed store request: {s}", .{@errorName(err)}),
    };
    if (request.protocol != protocol_version) return fail(a, message, "unsupported store protocol {d}", .{request.protocol});
    if (!std.mem.eql(u8, request.request, "store")) return fail(a, message, "unknown store request \"{s}\"", .{request.request});
    if (request.round != 0) return fail(a, message, "unexpected store round {d}: a bun.lock store takes 1 round", .{request.round});
    const os = bun_lock.npmOs(request.platform.os) orelse
        return fail(a, message, "unsupported platform: no npm name for os \"{s}\" (arch \"{s}\")", .{ request.platform.os, request.platform.arch });
    const cpu = bun_lock.npmCpu(request.platform.arch) orelse
        return fail(a, message, "unsupported platform: no npm name for arch \"{s}\" (os \"{s}\")", .{ request.platform.arch, request.platform.os });

    const lockfile = try onlyLockfile(a, request.store, request.lockfiles, message);
    const path = lockfile.path;
    var parse_message: []const u8 = "";
    const packages = bun_lock.parse(a, lockfile.contents, bun_lock.default_registry, &parse_message) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(a, message, "{s}: {s}", .{ path, parse_message }),
    };

    var archives: std.ArrayList(Archive) = .empty;
    for (packages) |p| {
        if (!bun_lock.matchesPlatform(p, os, cpu)) continue;
        try archives.append(a, .{ .url = p.url, .integrity = p.sri, .dest = p.cache_folder });
    }
    const no_files: []const []const u8 = &.{};
    return json(a, .{ .protocol = protocol_version, .store = .{ .archives = archives.items, .files = no_files, .check = false, .read_only = false } });
}

fn onlyLockfile(a: Allocator, name: []const u8, lockfiles: []const Lockfile, message: *[]const u8) Error!Lockfile {
    if (lockfiles.len == 1) return lockfiles[0];
    var paths: std.ArrayList(u8) = .empty;
    for (lockfiles, 0..) |l, i| {
        if (i > 0) try paths.appendSlice(a, ", ");
        try paths.appendSlice(a, l.path);
    }
    return fail(a, message, "store \"{s}\" takes exactly one lock file and was given {d}{s}{s}", .{ name, lockfiles.len, if (lockfiles.len == 0) "" else ": ", paths.items });
}

fn fail(a: Allocator, message: *[]const u8, comptime fmt: []const u8, args: anytype) Error {
    message.* = try std.fmt.allocPrint(a, fmt, args);
    return error.InvalidInput;
}

fn json(a: Allocator, value: anytype) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    jws.write(value) catch return error.OutOfMemory;
    return out.written();
}

pub fn failure(a: Allocator, message: []const u8) Allocator.Error![]const u8 {
    return json(a, .{ .protocol = protocol_version, .@"error" = message });
}
