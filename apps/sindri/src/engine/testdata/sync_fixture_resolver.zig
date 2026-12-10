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
    return pack("{\"protocol\":1,\"capabilities\":{\"sync\":2}}");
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
    if (std.mem.eql(u8, kind, "declare")) {
        try jws.objectField("protocol");
        try jws.write(2);
        try jws.objectField("files");
        try jws.write(&[_][]const u8{"**/*.fixture"});
        try jws.objectField("rules");
        try jws.write(.{
            .{ .rule = "fixture_lib", .kind = "required", .when = "every .fixture file" },
            .{ .rule = "fixture_test", .kind = "default", .when = "a .fixture file with a `test` line" },
            .{ .rule = "fixture_extra", .kind = "existing", .when = "a .fixture file with an `extra` line" },
        });
        try jws.objectField("options");
        try jws.write(.{.{ .name = "suffix", .type = "string", .about = "appended to each test target's name" }});
        try jws.endObject();
        return out.written();
    }

    const skips = request.object.get("skip").?.array.items;
    const suffix = if (request.object.get("options").?.object.get("suffix")) |v| v.string else "-test";
    try jws.objectField("protocol");
    try jws.write(2);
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
        var wants_test = false;
        var wants_extra = false;
        var obeys_skip = true;
        lines = std.mem.splitScalar(u8, contents, '\n');
        while (lines.next()) |line| {
            const l = std.mem.trim(u8, line, " \r");
            if (std.mem.eql(u8, l, "test")) wants_test = true;
            if (std.mem.eql(u8, l, "extra")) wants_extra = true;
            if (std.mem.eql(u8, l, "ignore-skip")) obeys_skip = false;
        }
        const extras = [_]struct { wanted: bool, rule: []const u8, suffix: []const u8 }{
            .{ .wanted = wants_test, .rule = "fixture_test", .suffix = suffix },
            .{ .wanted = wants_extra, .rule = "fixture_extra", .suffix = "-extra" },
        };
        for (extras) |e| {
            if (!e.wanted or (obeys_skip and skipped(skips, e.rule, dir))) continue;
            try jws.beginObject();
            try jws.objectField("rule");
            try jws.write(e.rule);
            try jws.objectField("name");
            try jws.write(try std.fmt.allocPrint(gpa, "{s}{s}", .{ name, e.suffix }));
            try jws.objectField("deps");
            try jws.write(.{.{ .dir = dir, .name = name }});
            try jws.endObject();
        }
        try jws.endArray();
        try jws.endObject();
    }
    try jws.endArray();
    try jws.endObject();
    return out.written();
}

fn skipped(skips: []const std.json.Value, rule: []const u8, dir: []const u8) bool {
    for (skips) |skip| {
        if (!std.mem.eql(u8, skip.object.get("rule").?.string, rule)) continue;
        for (skip.object.get("in").?.array.items) |pattern| {
            const p = pattern.string;
            if (std.mem.eql(u8, p, "**") or std.mem.eql(u8, p, dir)) return true;
            if (std.mem.endsWith(u8, p, "/**")) {
                const prefix = p[0 .. p.len - 3];
                if (std.mem.eql(u8, dir, prefix) or (std.mem.startsWith(u8, dir, prefix) and dir.len > prefix.len and dir[prefix.len] == '/')) return true;
            }
        }
    }
    return false;
}

fn value(line: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    return std.mem.trim(u8, line[prefix.len..], " \r");
}
