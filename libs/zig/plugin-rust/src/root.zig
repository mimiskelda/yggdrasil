const std = @import("std");
const Allocator = std.mem.Allocator;
pub const toml = @import("toml.zig");
pub const resolve = @import("resolve.zig");
pub const cargo_lock = @import("cargo_lock.zig");
pub const store = @import("store.zig");

pub const protocol_version = 1;

pub fn plugin(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    const request = std.json.parseFromSliceLeaky(struct { protocol: i64, request: []const u8 }, a, input, .{ .ignore_unknown_fields = true }) catch
        return pluginFailure(a, "malformed plugin request");
    if (request.protocol != protocol_version) return pluginFailure(a, "unsupported protocol");
    if (!std.mem.eql(u8, request.request, "plugin")) return pluginFailure(a, "unknown request");
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    jws.write(.{ .protocol = protocol_version, .capabilities = .{ .sync = protocol_version, .store = store.protocol_version } }) catch return error.OutOfMemory;
    return out.written();
}

fn pluginFailure(a: Allocator, message: []const u8) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    jws.write(.{ .protocol = protocol_version, .@"error" = message }) catch return error.OutOfMemory;
    return out.written();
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
            {
                try jws.objectField("files");
                try jws.write(p.files);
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
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    jws.write(.{ .@"error" = message }) catch return error.OutOfMemory;
    return out.written();
}

test {
    _ = toml;
    _ = resolve;
    _ = @import("resolve_test.zig");
    _ = @import("cargo_lock_test.zig");
    _ = @import("store_test.zig");
}
