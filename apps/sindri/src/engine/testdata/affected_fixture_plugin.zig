const std = @import("std");

const gpa = std.heap.wasm_allocator;

export fn sindri_alloc(len: i32) i32 {
    const buf = gpa.alloc(u8, @intCast(len)) catch unreachable;
    return @intCast(@intFromPtr(buf.ptr));
}

export fn sindri_plugin(_: i32, _: i32) i64 {
    return pack("{\"protocol\":1,\"capabilities\":{\"affected\":1}}");
}

export fn sindri_affected(ptr: i32, len: i32) i64 {
    const input = @as([*]const u8, @ptrFromInt(@as(usize, @intCast(ptr))))[0..@intCast(len)];
    const out = respond(input) catch |err| failure("fixture: {s}", .{@errorName(err)});
    return pack(out);
}

fn pack(out: []const u8) i64 {
    return (@as(i64, @intCast(@intFromPtr(out.ptr))) << 32) | @as(i64, @intCast(out.len));
}

fn failure(comptime fmt: []const u8, args: anytype) []const u8 {
    const msg = std.fmt.allocPrint(gpa, fmt, args) catch unreachable;
    return std.json.Stringify.valueAlloc(gpa, .{ .protocol = 1, .@"error" = msg }, .{}) catch unreachable;
}

fn global(msg: []const u8) []const u8 {
    return std.json.Stringify.valueAlloc(gpa, .{ .protocol = 1, .global = msg }, .{}) catch unreachable;
}

fn named(path: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, path, name)) return true;
    return path.len > name.len and std.mem.endsWith(u8, path, name) and path[path.len - name.len - 1] == '/';
}

fn dirname(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "";
    return path[0..slash];
}

fn optString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

const Versions = std.StringHashMapUnmanaged([]const u8);

const Parsed = union(enum) {
    versions: Versions,
    reply: []const u8,
};

fn parseLock(path: []const u8, text: []const u8) !Parsed {
    var versions: Versions = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const first = words.next() orelse continue;
        const rest = std.mem.trim(u8, line[first.len..], " \t");
        if (std.mem.eql(u8, first, "trap")) @panic("fixture trap");
        if (std.mem.eql(u8, first, "error")) return .{ .reply = failure("{s}", .{rest}) };
        if (std.mem.eql(u8, first, "global")) return .{ .reply = global(rest) };
        const version = words.next() orelse return .{ .reply = failure("cannot parse {s}", .{path}) };
        if (words.next() != null) return .{ .reply = failure("cannot parse {s}", .{path}) };
        try versions.put(gpa, first, version);
    }
    return .{ .versions = versions };
}

const ChangedSet = std.StringHashMapUnmanaged(void);

fn nearestLock(lock_dirs: std.StringHashMapUnmanaged(ChangedSet), pkg: []const u8) ?ChangedSet {
    var dir = pkg;
    while (true) {
        if (lock_dirs.get(dir)) |s| return s;
        if (dir.len == 0) return null;
        dir = dirname(dir);
    }
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn respond(input: []const u8) ![]const u8 {
    const request = (try std.json.parseFromSliceLeaky(std.json.Value, gpa, input, .{})).object;
    const kind = optString(request, "request") orelse return failure("missing request kind", .{});

    if (std.mem.eql(u8, kind, "files")) return "{\"protocol\":1,\"files\":[\"**/deps.lock\",\"**/uses.txt\"]}";
    if (!std.mem.eql(u8, kind, "affected")) return failure("unknown request {s}", .{kind});

    const files = request.get("files").?.array.items;
    const changed = request.get("changed").?.array.items;

    var lock_dirs: std.StringHashMapUnmanaged(ChangedSet) = .empty;
    for (files) |f| {
        const path = f.object.get("path").?.string;
        if (named(path, "deps.lock")) try lock_dirs.put(gpa, dirname(path), .empty);
    }

    for (changed) |c| {
        const path = c.object.get("path").?.string;
        if (!named(path, "deps.lock")) continue;
        const entry = for (files) |f| {
            if (std.mem.eql(u8, f.object.get("path").?.string, path)) break f.object;
        } else return failure("no contents for {s}", .{path});
        var sides: [2]Versions = .{ .empty, .empty };
        for ([_][]const u8{ "head", "base" }, 0..) |side, i| {
            const text = optString(entry, side) orelse continue;
            switch (try parseLock(path, text)) {
                .reply => |r| return r,
                .versions => |v| sides[i] = v,
            }
        }
        const set = (try lock_dirs.getOrPutValue(gpa, dirname(path), .empty)).value_ptr;
        for ([_]usize{ 0, 1 }) |i| {
            var it = sides[i].iterator();
            while (it.next()) |kv| {
                const other = sides[1 - i].get(kv.key_ptr.*);
                if (other == null or !std.mem.eql(u8, other.?, kv.value_ptr.*)) try set.put(gpa, kv.key_ptr.*, {});
            }
        }
    }

    var packages: std.ArrayList([]const u8) = .empty;
    for (files) |f| {
        const path = f.object.get("path").?.string;
        if (!named(path, "uses.txt")) continue;
        const text = optString(f.object, "head") orelse optString(f.object, "base") orelse continue;
        const pkg = dirname(path);
        const set = nearestLock(lock_dirs, pkg) orelse continue;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const module = std.mem.trim(u8, raw, " \t\r");
            if (module.len == 0) continue;
            if (set.contains(module)) {
                try packages.append(gpa, pkg);
                break;
            }
        }
    }
    std.mem.sort([]const u8, packages.items, {}, lessThan);

    var targets: std.ArrayList([]const u8) = .empty;
    if (request.get("targets")) |ts| for (ts.array.items) |t| {
        const rule = optString(t.object, "rule") orelse continue;
        if (std.mem.eql(u8, rule, "fixture_all")) try targets.append(gpa, t.object.get("label").?.string);
    };

    return std.json.Stringify.valueAlloc(gpa, .{ .protocol = 1, .packages = packages.items, .targets = targets.items }, .{});
}
