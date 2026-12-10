const std = @import("std");

const gpa = std.heap.wasm_allocator;
const protocol = 3;

export fn sindri_alloc(len: i32) i32 {
    const buf = gpa.alloc(u8, @intCast(len)) catch unreachable;
    return @intCast(@intFromPtr(buf.ptr));
}

export fn sindri_plugin(_: i32, _: i32) i64 {
    return pack("{\"protocol\":1,\"capabilities\":{\"affected\":3,\"store\":4}}");
}

export fn sindri_affected(ptr: i32, len: i32) i64 {
    const input = @as([*]const u8, @ptrFromInt(@as(usize, @intCast(ptr))))[0..@intCast(len)];
    const out = respond(input) catch |err| failure("fixture: {s}", .{@errorName(err)});
    return pack(out);
}

export fn sindri_store(ptr: i32, len: i32) i64 {
    const input = @as([*]const u8, @ptrFromInt(@as(usize, @intCast(ptr))))[0..@intCast(len)];
    const out = storePlan(input) catch |err| std.json.Stringify.valueAlloc(gpa, .{ .protocol = 4, .@"error" = @errorName(err) }, .{}) catch unreachable;
    return pack(out);
}

fn pack(out: []const u8) i64 {
    return (@as(i64, @intCast(@intFromPtr(out.ptr))) << 32) | @as(i64, @intCast(out.len));
}

fn failure(comptime fmt: []const u8, args: anytype) []const u8 {
    const msg = std.fmt.allocPrint(gpa, fmt, args) catch unreachable;
    return std.json.Stringify.valueAlloc(gpa, .{ .protocol = protocol, .@"error" = msg }, .{}) catch unreachable;
}

fn global(msg: []const u8) []const u8 {
    return std.json.Stringify.valueAlloc(gpa, .{ .protocol = protocol, .global = msg }, .{}) catch unreachable;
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

    if (std.mem.eql(u8, kind, "files")) return "{\"protocol\":3,\"files\":[\"**/deps.lock\",\"**/uses.txt\"]}";
    if (!std.mem.eql(u8, kind, "affected")) return failure("unknown request {s}", .{kind});

    const files = request.get("files").?.array.items;
    const changed = request.get("changed").?.array.items;
    if (changedStoreLock(request, changed)) |found| return respondStore(request, files, found.store, found.path);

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
    return answer(request, &packages);
}

fn answer(request: std.json.ObjectMap, packages: *std.ArrayList([]const u8)) ![]const u8 {
    std.mem.sort([]const u8, packages.items, {}, lessThan);
    var targets: std.ArrayList([]const u8) = .empty;
    if (request.get("targets")) |ts| for (ts.array.items) |t| {
        const rule = optString(t.object, "rule") orelse continue;
        if (std.mem.eql(u8, rule, "fixture_all")) try targets.append(gpa, t.object.get("label").?.string);
    };
    return std.json.Stringify.valueAlloc(gpa, .{ .protocol = protocol, .packages = packages.items, .targets = targets.items }, .{});
}

const StoreLock = struct {
    versions: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    deps: std.StringHashMapUnmanaged([]const []const u8) = .empty,
    hidden: std.StringHashMapUnmanaged(void) = .empty,
    echo: ?[]const []const u8 = null,
    wide: ?usize = null,

    fn parse(text: []const u8) !StoreLock {
        var lock: StoreLock = .{};
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            var words: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeAny(u8, raw, " \t\r");
            while (it.next()) |w| try words.append(gpa, w);
            if (words.items.len == 0) continue;
            const first = words.items[0];
            const rest = words.items[1..];
            if (std.mem.eql(u8, first, "echo")) {
                lock.echo = rest;
            } else if (std.mem.eql(u8, first, "wide")) {
                lock.wide = try std.fmt.parseInt(usize, rest[0], 10);
            } else if (std.mem.eql(u8, first, "nostore")) {
                for (rest) |n| try lock.hidden.put(gpa, n, {});
            } else {
                if (rest.len == 0) return error.BadStoreLockLine;
                try lock.versions.put(gpa, first, rest[0]);
                try lock.deps.put(gpa, first, rest[1..]);
            }
        }
        return lock;
    }
};

fn storePlan(input: []const u8) ![]const u8 {
    const request = (try std.json.parseFromSliceLeaky(std.json.Value, gpa, input, .{})).object;
    if (!std.mem.eql(u8, request.get("request").?.string, "store")) return error.UnexpectedRequest;
    var out: std.Io.Writer.Allocating = .init(gpa);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    try jws.beginObject();
    try jws.objectField("protocol");
    try jws.write(4);
    try jws.objectField("store");
    try jws.beginObject();
    try jws.objectField("files");
    try jws.beginArray();
    for (request.get("lockfiles").?.array.items) |lf| {
        const lock = try StoreLock.parse(lf.object.get("contents").?.string);
        for (lock.versions.keys(), lock.versions.values()) |name, version| {
            if (lock.hidden.contains(name)) continue;
            var contents: std.ArrayList(u8) = .empty;
            for (lock.deps.get(name).?) |d| try contents.print(gpa, "{s}\n", .{d});
            try jws.write(.{ .path = try std.fmt.allocPrint(gpa, "{s}@{s}/deps.txt", .{ name, version }), .contents = contents.items });
        }
    }
    try jws.endArray();
    try jws.endObject();
    try jws.endObject();
    return out.written();
}

const LockRef = struct { store: []const u8, path: []const u8 };

fn changedStoreLock(request: std.json.ObjectMap, changed: []const std.json.Value) ?LockRef {
    const stores = request.get("stores") orelse return null;
    for (stores.array.items) |st| for (st.object.get("lockfiles").?.array.items) |lf| {
        for (changed) |c| if (std.mem.eql(u8, c.object.get("path").?.string, lf.string)) return .{ .store = st.object.get("label").?.string, .path = lf.string };
    };
    return null;
}

const Known = std.StringArrayHashMapUnmanaged([]const []const u8);

fn reach(known: *const Known, lock: *const StoreLock, roots: []const []const u8, need: ?*std.StringArrayHashMapUnmanaged(void)) !std.StringHashMapUnmanaged(void) {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var queue: std.ArrayList([]const u8) = .empty;
    for (roots) |r| if (!(try seen.getOrPut(gpa, r)).found_existing) try queue.append(gpa, r);
    var i: usize = 0;
    while (i < queue.items.len) : (i += 1) {
        const name = queue.items[i];
        const deps = known.get(name) orelse {
            if (need) |n| if (lock.versions.contains(name)) try n.put(gpa, name, {});
            continue;
        };
        for (deps) |d| if (!(try seen.getOrPut(gpa, d)).found_existing) try queue.append(gpa, d);
    }
    return seen;
}

fn usesOf(text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0) try out.append(gpa, line);
    }
    return out.items;
}

fn respondStore(request: std.json.ObjectMap, files: []const std.json.Value, store_name: []const u8, lock_path: []const u8) ![]const u8 {
    const entry = for (files) |f| {
        if (std.mem.eql(u8, f.object.get("path").?.string, lock_path)) break f.object;
    } else return failure("no contents for {s}", .{lock_path});
    const head = try StoreLock.parse(optString(entry, "head") orelse "");
    const base = try StoreLock.parse(optString(entry, "base") orelse "");
    const round = request.get("round").?.integer;

    if (head.echo) |args| {
        if (round == 0) return std.json.Stringify.valueAlloc(gpa, .{ .protocol = protocol, .read = .{ .store = args[0], .paths = args[1..] } }, .{});
        const echoed = try std.json.Stringify.valueAlloc(gpa, request.get("store").?, .{});
        return failure("{s}", .{echoed});
    }
    if (head.wide) |n| {
        const paths = try gpa.alloc([]const u8, n);
        for (paths, 0..) |*p, i| p.* = try std.fmt.allocPrint(gpa, "w{d}@1/deps.txt", .{i});
        return std.json.Stringify.valueAlloc(gpa, .{ .protocol = protocol, .read = .{ .store = store_name, .paths = paths } }, .{});
    }

    var known: Known = .empty;
    if (request.get("state")) |state| if (state == .object) {
        var it = state.object.get("known").?.object.iterator();
        while (it.next()) |kv| {
            const deps = try gpa.alloc([]const u8, kv.value_ptr.array.items.len);
            for (deps, kv.value_ptr.array.items) |*d, v| d.* = v.string;
            try known.put(gpa, kv.key_ptr.*, deps);
        }
    };
    if (request.get("store")) |store| {
        for (store.object.get("missing").?.array.items) |m| return global(try std.fmt.allocPrint(gpa, "store file {s} is missing", .{m.string}));
        for (store.object.get("files").?.array.items) |f| {
            const path = f.object.get("path").?.string;
            const at = std.mem.findScalar(u8, path, '@') orelse return failure("unexpected store file {s}", .{path});
            try known.put(gpa, path[0..at], try usesOf(f.object.get("contents").?.string));
        }
    }

    var roots: std.ArrayList([]const u8) = .empty;
    for (files) |f| {
        const path = f.object.get("path").?.string;
        if (!named(path, "uses.txt")) continue;
        try roots.appendSlice(gpa, try usesOf(optString(f.object, "head") orelse continue));
    }
    var need: std.StringArrayHashMapUnmanaged(void) = .empty;
    _ = try reach(&known, &head, roots.items, &need);
    if (need.count() > 0) {
        var paths: std.ArrayList([]const u8) = .empty;
        for (need.keys()) |n| try paths.append(gpa, try std.fmt.allocPrint(gpa, "{s}@{s}/*.txt", .{ n, head.versions.get(n).? }));
        return std.json.Stringify.valueAlloc(gpa, .{
            .protocol = protocol,
            .read = .{ .store = store_name, .paths = paths.items },
            .state = .{ .known = std.json.ArrayHashMap([]const []const u8){ .map = known } },
        }, .{});
    }

    var changed_modules: std.StringHashMapUnmanaged(void) = .empty;
    for ([_]*const StoreLock{ &head, &base }, [_]*const StoreLock{ &base, &head }) |x, y| {
        for (x.versions.keys(), x.versions.values()) |name, version| {
            const other = y.versions.get(name);
            if (other == null or !std.mem.eql(u8, other.?, version)) try changed_modules.put(gpa, name, {});
        }
    }
    var packages: std.ArrayList([]const u8) = .empty;
    for (files) |f| {
        const path = f.object.get("path").?.string;
        if (!named(path, "uses.txt")) continue;
        const uses = try usesOf(optString(f.object, "head") orelse continue);
        var reached = try reach(&known, &head, uses, null);
        var it = reached.keyIterator();
        while (it.next()) |name| if (changed_modules.contains(name.*)) {
            try packages.append(gpa, dirname(path));
            break;
        };
    }
    return answer(request, &packages);
}
