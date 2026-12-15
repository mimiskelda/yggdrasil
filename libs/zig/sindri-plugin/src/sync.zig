const std = @import("std");
const Allocator = std.mem.Allocator;
const glob = @import("glob.zig");
const reply = @import("reply.zig");

pub const protocol_version = 3;

pub const Kind = enum { required, default, existing };

pub const any_rule = "*";

pub const Rule = struct {
    rule: []const u8,
    kind: Kind,
    name: ?[]const u8 = null,
    when: []const u8,
};

pub const OptionType = enum { string, strings, bool };

pub const Option = struct {
    name: []const u8,
    type: OptionType,
    about: []const u8,
};

pub const Skip = struct {
    rule: []const u8,
    in: []const []const u8,
};

pub const Skips = struct {
    list: []const Skip = &.{},

    pub fn has(self: Skips, rule: []const u8, dir: []const u8) bool {
        for (self.list) |s| {
            if (!std.mem.eql(u8, s.rule, rule)) continue;
            for (s.in) |pattern| if (glob.match(pattern, dir)) return true;
        }
        return false;
    }
};

pub const Dep = union(enum) {
    import: []const u8,
    target: struct { dir: []const u8, name: []const u8 },
};

pub const Attr = struct {
    key: []const u8,
    value: []const u8,
};

pub const Target = struct {
    dir: []const u8,
    rule: []const u8,
    name: []const u8,
    srcs: []const []const u8 = &.{},
    globs: []const []const u8 = &.{},
    files: ?[]const []const u8 = null,
    provides: []const []const u8 = &.{},
    deps: []const Dep = &.{},
    attrs: []const Attr = &.{},
};

pub const Declaration = struct {
    files: []const []const u8,
    paths: ?[]const []const u8 = null,
    rules: []const Rule,
    options: []const Option = &.{},
};

pub fn declare(a: Allocator, declaration: Declaration) Allocator.Error![]const u8 {
    return reply.jsonOptions(a, .{
        .protocol = protocol_version,
        .files = declaration.files,
        .paths = declaration.paths,
        .rules = declaration.rules,
        .options = declaration.options,
    }, .{ .emit_null_optional_fields = false });
}

pub fn failure(a: Allocator, message: []const u8) Allocator.Error![]const u8 {
    return reply.json(a, .{ .protocol = protocol_version, .@"error" = message });
}

pub const Error = error{InvalidInput} || Allocator.Error;

pub fn Input(comptime File: type) type {
    return struct {
        files: []const File,
        paths: ?[]const []const u8,
        skips: Skips,
    };
}

pub fn respond(
    a: Allocator,
    input: []const u8,
    comptime File: type,
    declaration: Declaration,
    comptime resolve: fn (Allocator, Input(File), *[]const u8) Error![]const Target,
) Allocator.Error![]const u8 {
    const Request = struct {
        protocol: i64,
        request: []const u8,
        files: []const File = &.{},
        paths: ?[]const []const u8 = null,
        skip: []const Skip = &.{},
    };
    const request = std.json.parseFromSliceLeaky(Request, a, input, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failure(a, "malformed sync request"),
    };
    if (request.protocol != protocol_version)
        return failure(a, try std.fmt.allocPrint(a, "unsupported sync protocol {d}", .{request.protocol}));
    if (std.mem.eql(u8, request.request, "declare")) return declare(a, declaration);
    if (!std.mem.eql(u8, request.request, "resolve")) return failure(a, "unknown request");

    var message: []const u8 = "";
    const targets = resolve(a, .{ .files = request.files, .paths = request.paths, .skips = .{ .list = request.skip } }, &message) catch |err| switch (err) {
        error.InvalidInput => return failure(a, message),
        error.OutOfMemory => return error.OutOfMemory,
    };
    return packages(a, targets);
}

pub fn packages(a: Allocator, targets: []const Target) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    writePackages(&jws, targets) catch return error.OutOfMemory;
    return out.written();
}

fn writePackages(jws: *std.json.Stringify, targets: []const Target) std.Io.Writer.Error!void {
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
        while (i < targets.len and std.mem.eql(u8, targets[i].dir, dir)) : (i += 1) try writeTarget(jws, targets[i]);
        try jws.endArray();
        try jws.endObject();
    }
    try jws.endArray();
    try jws.endObject();
}

fn writeTarget(jws: *std.json.Stringify, t: Target) std.Io.Writer.Error!void {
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
