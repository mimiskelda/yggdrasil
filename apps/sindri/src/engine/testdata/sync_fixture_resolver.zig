const std = @import("std");

const gpa = std.heap.wasm_allocator;

extern "sindri" fn rule_error(ptr: [*]const u8, len: usize) void;

export fn sindri_alloc(len: i32) i32 {
    const buf = gpa.alloc(u8, @intCast(len)) catch unreachable;
    return @intCast(@intFromPtr(buf.ptr));
}

fn pack(out: []const u8) i64 {
    return (@as(i64, @intCast(@intFromPtr(out.ptr))) << 32) | @as(i64, @intCast(out.len));
}

export fn sindri_plugin(_: i32, _: i32) i64 {
    return pack("{\"protocol\":1,\"capabilities\":{\"sync\":1}}");
}

export fn sindri_resolve(ptr: i32, len: i32) i64 {
    const input = @as([*]const u8, @ptrFromInt(@as(usize, @intCast(ptr))))[0..@intCast(len)];
    const out = respond(input) catch |err| std.fmt.allocPrint(gpa, "{{\"error\":\"fixture: {s}\"}}", .{@errorName(err)}) catch unreachable;
    return pack(out);
}

fn respond(input: []const u8) ![]const u8 {
    const request = try std.json.parseFromSliceLeaky(std.json.Value, gpa, input, .{});
    const kind = request.object.get("request").?.string;
    var out: std.Io.Writer.Allocating = .init(gpa);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    try jws.beginObject();
    if (std.mem.eql(u8, kind, "files")) {
        try jws.objectField("protocol");
        try jws.write(1);
        try jws.objectField("files");
        try jws.write(&[_][]const u8{"**/*.fixture"});
        try jws.endObject();
        return out.written();
    }

    try jws.objectField("protocol");
    try jws.write(1);
    try jws.objectField("packages");
    try jws.beginArray();
    for (request.object.get("files").?.array.items) |file| {
        const path = file.object.get("path").?.string;
        const contents = file.object.get("contents").?.string;
        const slash = std.mem.findScalarLast(u8, path, '/');
        const dir = if (slash) |s| path[0..s] else "";
        const base = if (slash) |s| path[s + 1 ..] else path;
        const name = base[0 .. base.len - ".fixture".len];

        var rule: []const u8 = "fixture_lib";
        var provides: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, contents, '\n');
        while (lines.next()) |line| {
            if (value(line, "rule ")) |v| rule = v;
            if (value(line, "provides ")) |v| try provides.append(gpa, v);
            if (value(line, "error ")) |v| {
                var err_out: std.Io.Writer.Allocating = .init(gpa);
                var err_jws: std.json.Stringify = .{ .writer = &err_out.writer };
                try err_jws.write(.{ .@"error" = v });
                return err_out.written();
            }
            if (value(line, "crash ")) |v| {
                rule_error(v.ptr, v.len);
                @trap();
            }
        }

        try jws.beginObject();
        try jws.objectField("dir");
        try jws.write(dir);
        try jws.objectField("targets");
        try jws.beginArray();
        try jws.beginObject();
        try jws.objectField("rule");
        try jws.write(rule);
        try jws.objectField("name");
        try jws.write(name);
        try jws.objectField("srcs");
        try jws.beginArray();
        try jws.write(base);
        if (request.object.get("stores")) |stores| for (stores.array.items) |store| {
            var lockfiles: std.ArrayList(u8) = .empty;
            for (store.object.get("lockfiles").?.array.items, 0..) |lockfile, i| {
                if (i > 0) try lockfiles.append(gpa, '+');
                try lockfiles.appendSlice(gpa, lockfile.string);
            }
            try jws.write(try std.fmt.allocPrint(gpa, "store:{s}:{s}:{s}", .{ store.object.get("name").?.string, store.object.get("lockfile").?.string, lockfiles.items }));
        };
        try jws.endArray();
        try jws.objectField("provides");
        try jws.write(provides.items);
        try jws.objectField("attrs");
        try jws.beginObject();
        lines = std.mem.splitScalar(u8, contents, '\n');
        while (lines.next()) |line| {
            if (value(line, "attr ")) |v| {
                const space = std.mem.findScalar(u8, v, ' ') orelse return error.BadAttrLine;
                try jws.objectField(v[0..space]);
                try jws.write(v[space + 1 ..]);
            }
        }
        try jws.endObject();
        try jws.objectField("deps");
        try jws.beginArray();
        lines = std.mem.splitScalar(u8, contents, '\n');
        while (lines.next()) |line| {
            if (value(line, "import ")) |v| try jws.write(.{ .import = v });
            if (value(line, "target ")) |v| {
                const colon = std.mem.findScalar(u8, v, ':') orelse return error.BadTargetLine;
                try jws.write(.{ .dir = v[0..colon], .name = v[colon + 1 ..] });
            }
        }
        try jws.endArray();
        try jws.endObject();
        try jws.endArray();
        try jws.endObject();
    }
    try jws.endArray();
    try jws.endObject();
    return out.written();
}

fn value(line: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    return std.mem.trim(u8, line[prefix.len..], " \r");
}
