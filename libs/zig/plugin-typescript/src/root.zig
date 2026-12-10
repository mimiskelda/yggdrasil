const std = @import("std");
const Allocator = std.mem.Allocator;
const sdk = @import("sindri_plugin");
pub const scan = @import("scan.zig");
pub const resolve = @import("resolve.zig");
pub const bun_lock = @import("bun_lock.zig");
pub const store = @import("store.zig");

pub const protocol_version = sdk.reply.protocol_version;

pub fn plugin(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    return sdk.reply.handshake(a, input, .{ .sync = protocol_version, .store = store.protocol_version });
}

const Request = struct {
    protocol: i64,
    request: []const u8,
    files: []const resolve.File = &.{},
};

pub fn respond(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    const request = std.json.parseFromSliceLeaky(Request, a, input, .{ .ignore_unknown_fields = true }) catch
        return failure(a, "malformed request");
    if (request.protocol != protocol_version) return failure(a, "unsupported protocol");

    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    if (std.mem.eql(u8, request.request, "files")) {
        jws.write(.{ .protocol = protocol_version, .files = resolve.file_globs }) catch return error.OutOfMemory;
        return out.written();
    }
    if (!std.mem.eql(u8, request.request, "resolve")) return failure(a, "unknown request");

    var message: []const u8 = "";
    const packages = resolve.resolve(a, request.files, &message) catch |err| switch (err) {
        error.InvalidInput => return failure(a, message),
        error.OutOfMemory => return error.OutOfMemory,
    };
    writePackages(&jws, packages) catch return error.OutOfMemory;
    return out.written();
}

fn writePackages(jws: *std.json.Stringify, packages: []const resolve.Package) std.Io.Writer.Error!void {
    try jws.beginObject();
    try jws.objectField("protocol");
    try jws.write(protocol_version);
    try jws.objectField("packages");
    try jws.beginArray();
    var i: usize = 0;
    while (i < packages.len) {
        const dir = packages[i].dir;
        try jws.beginObject();
        try jws.objectField("dir");
        try jws.write(dir);
        try jws.objectField("targets");
        try jws.beginArray();
        while (i < packages.len and std.mem.eql(u8, packages[i].dir, dir)) : (i += 1) {
            const p = packages[i];
            try jws.beginObject();
            try jws.objectField("rule");
            try jws.write(p.rule);
            try jws.objectField("name");
            try jws.write(p.name);
            try jws.objectField("srcs");
            try jws.write(p.srcs);
            try jws.objectField("globs");
            try jws.write(p.globs);
            if (p.files) |files| {
                try jws.objectField("files");
                try jws.write(files);
            }
            try jws.objectField("provides");
            try jws.write(p.provides);
            try jws.objectField("deps");
            try jws.beginArray();
            for (p.deps) |d| switch (d) {
                .import => |key| try jws.write(.{ .import = key }),
                .target => |t| try jws.write(.{ .dir = t.dir, .name = t.name }),
            };
            try jws.endArray();
            try jws.endObject();
        }
        try jws.endArray();
        try jws.endObject();
    }
    try jws.endArray();
    try jws.endObject();
}

fn failure(a: Allocator, message: []const u8) Allocator.Error![]const u8 {
    return sdk.reply.json(a, .{ .@"error" = message });
}

test {
    _ = scan;
    _ = resolve;
    _ = @import("resolve_test.zig");
    _ = @import("bun_lock_test.zig");
    _ = @import("store_test.zig");
}
