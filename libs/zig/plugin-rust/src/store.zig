const std = @import("std");
const Allocator = std.mem.Allocator;
const cargo_lock = @import("cargo_lock.zig");

pub const protocol_version = 3;
pub const download_base = "https://static.crates.io/crates";

const Lockfile = struct {
    path: []const u8,
    contents: []const u8,
};

const Request = struct {
    protocol: i64,
    request: []const u8,
    store: []const u8 = "",
    lockfiles: []const Lockfile,
    round: i64 = 0,
};

const Archive = struct {
    url: []const u8,
    sha256: []const u8,
    format: []const u8 = "tar_gz",
    strip_components: u32 = 1,
    normalize: bool = true,
    dest: []const u8,
};

const File = struct {
    path: []const u8,
    contents: []const u8,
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
        else => {
            message.* = try std.fmt.allocPrint(a, "malformed store request: {s}", .{@errorName(err)});
            return error.InvalidInput;
        },
    };
    if (request.protocol != protocol_version) {
        message.* = try std.fmt.allocPrint(a, "unsupported store protocol {d}", .{request.protocol});
        return error.InvalidInput;
    }
    if (!std.mem.eql(u8, request.request, "store")) {
        message.* = try std.fmt.allocPrint(a, "unknown store request \"{s}\"", .{request.request});
        return error.InvalidInput;
    }
    if (request.round != 0) {
        message.* = try std.fmt.allocPrint(a, "unexpected store round {d}: the cargo_crates store takes 1 round", .{request.round});
        return error.InvalidInput;
    }
    const lockfile = try onlyLockfile(a, request.store, request.lockfiles, message);
    var parse_message: []const u8 = "";
    const lock = cargo_lock.parse(a, lockfile.contents, &parse_message) catch |err| switch (err) {
        error.InvalidInput => {
            message.* = try std.fmt.allocPrint(a, "{s}: {s}", .{ lockfile.path, parse_message });
            return error.InvalidInput;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };

    const archives = try a.alloc(Archive, lock.crates.len);
    const files = try a.alloc(File, lock.crates.len);
    for (lock.crates, archives, files) |*c, *archive, *file| {
        const dest = try std.fmt.allocPrint(a, "{s}-{s}", .{ c.name, c.version });
        archive.* = .{
            .url = try std.fmt.allocPrint(a, "{s}/{s}/{s}.crate", .{ download_base, c.name, dest }),
            .sha256 = &c.checksum,
            .dest = dest,
        };
        file.* = .{
            .path = try std.fmt.allocPrint(a, "{s}/.cargo-checksum.json", .{dest}),
            .contents = try std.fmt.allocPrint(a, "{{\"files\":{{}},\"package\":\"{s}\"}}", .{&c.checksum}),
        };
    }
    return json(a, .{ .protocol = protocol_version, .store = .{ .archives = archives, .files = files, .check = false } });
}

fn onlyLockfile(a: Allocator, name: []const u8, lockfiles: []const Lockfile, message: *[]const u8) Error!Lockfile {
    if (lockfiles.len == 1) return lockfiles[0];
    var paths: std.ArrayList(u8) = .empty;
    for (lockfiles, 0..) |l, i| {
        if (i > 0) try paths.appendSlice(a, ", ");
        try paths.appendSlice(a, l.path);
    }
    message.* = try std.fmt.allocPrint(a, "store \"{s}\" takes exactly one lock file and was given {d}{s}{s}", .{ name, lockfiles.len, if (lockfiles.len == 0) "" else ": ", paths.items });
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
