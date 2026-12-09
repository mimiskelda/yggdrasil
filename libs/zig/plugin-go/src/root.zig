const std = @import("std");
const Allocator = std.mem.Allocator;
pub const go_sum = @import("go_sum.zig");
pub const go_mod = @import("go_mod.zig");
pub const go_work = @import("go_work.zig");
pub const go_source = @import("go_source.zig");
pub const go_root = @import("go_root.zig");
pub const semver = @import("semver.zig");
pub const module_path = @import("module_path.zig");
pub const store = @import("store.zig");
pub const sync = @import("sync.zig");
pub const affected = @import("affected.zig");

pub const protocol_version = 1;

pub fn plugin(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    const request = std.json.parseFromSliceLeaky(struct { protocol: i64, request: []const u8 }, a, input, .{ .ignore_unknown_fields = true }) catch
        return reply(a, .{ .protocol = protocol_version, .@"error" = "malformed plugin request" });
    if (request.protocol != protocol_version) return reply(a, .{ .protocol = protocol_version, .@"error" = "unsupported protocol" });
    if (!std.mem.eql(u8, request.request, "plugin")) return reply(a, .{ .protocol = protocol_version, .@"error" = "unknown request" });
    return reply(a, .{ .protocol = protocol_version, .capabilities = .{ .sync = protocol_version, .store = store.protocol_version, .affected = affected.protocol_version } });
}

fn reply(a: Allocator, value: anytype) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    jws.write(value) catch return error.OutOfMemory;
    return out.written();
}

const ResolveRequest = struct {
    protocol: i64,
    request: []const u8,
    files: []const sync.File = &.{},
    stores: []const sync.Store = &.{},
};

pub fn resolve(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    const request = std.json.parseFromSliceLeaky(ResolveRequest, a, input, .{ .ignore_unknown_fields = true }) catch
        return reply(a, .{ .@"error" = "malformed resolve request" });
    if (request.protocol != protocol_version) return reply(a, .{ .@"error" = "unsupported protocol" });
    if (std.mem.eql(u8, request.request, "files")) return reply(a, .{ .protocol = protocol_version, .files = sync.file_globs });
    if (!std.mem.eql(u8, request.request, "resolve")) return reply(a, .{ .@"error" = "unknown request" });

    var message: []const u8 = "";
    const targets = sync.resolve(a, request.files, request.stores, &message) catch |err| switch (err) {
        error.InvalidInput => return reply(a, .{ .@"error" = message }),
        error.OutOfMemory => return error.OutOfMemory,
    };
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    writePackages(&jws, targets) catch return error.OutOfMemory;
    return out.written();
}

fn writePackages(jws: *std.json.Stringify, targets: []const sync.Target) std.Io.Writer.Error!void {
    try jws.beginObject();
    try jws.objectField("protocol");
    try jws.write(protocol_version);
    try jws.objectField("packages");
    try jws.beginArray();
    var i: usize = 0;
    while (i < targets.len) {
        const dir = targets[i].dir;
        try jws.beginObject();
        try jws.objectField("dir");
        try jws.write(dir);
        try jws.objectField("targets");
        try jws.beginArray();
        while (i < targets.len and std.mem.eql(u8, targets[i].dir, dir)) : (i += 1) {
            const t = targets[i];
            try jws.beginObject();
            try jws.objectField("rule");
            try jws.write(t.rule);
            try jws.objectField("name");
            try jws.write(t.name);
            try jws.objectField("srcs");
            try jws.write(t.srcs);
            try jws.objectField("globs");
            try jws.write(t.globs);
            if (t.files) |files| {
                try jws.objectField("files");
                try jws.write(files);
            }
            try jws.objectField("provides");
            try jws.write(t.provides);
            try jws.objectField("deps");
            try jws.beginArray();
            for (t.deps) |d| switch (d) {
                .import => |key| try jws.write(.{ .import = key }),
                .target => |target| try jws.write(.{ .dir = target.dir, .name = target.name }),
            };
            try jws.endArray();
            if (t.attrs.len > 0) {
                try jws.objectField("attrs");
                try jws.beginObject();
                for (t.attrs) |attr| {
                    try jws.objectField(attr.key);
                    try jws.write(attr.value);
                }
                try jws.endObject();
            }
            try jws.endObject();
        }
        try jws.endArray();
        try jws.endObject();
    }
    try jws.endArray();
    try jws.endObject();
}

test {
    _ = @import("root_test.zig");
    _ = @import("go_sum_test.zig");
    _ = @import("module_path_test.zig");
    _ = @import("store_test.zig");
    _ = @import("go_mod_test.zig");
    _ = @import("go_source_test.zig");
    _ = @import("sync_test.zig");
    _ = @import("affected_test.zig");
    _ = @import("semver_test.zig");
}
