const std = @import("std");

const gpa = std.heap.wasm_allocator;

export fn sindri_alloc(len: i32) i32 {
    const buf = gpa.alloc(u8, @intCast(len)) catch unreachable;
    return @intCast(@intFromPtr(buf.ptr));
}

export fn sindri_plugin(_: i32, _: i32) i64 {
    return pack("{\"protocol\":1,\"capabilities\":{\"store\":2}}");
}

export fn sindri_store(ptr: i32, len: i32) i64 {
    const input = @as([*]const u8, @ptrFromInt(@as(usize, @intCast(ptr))))[0..@intCast(len)];
    const out = respond(input) catch |err| failure("fixture: {s}", .{@errorName(err)});
    return pack(out);
}

fn pack(out: []const u8) i64 {
    return (@as(i64, @intCast(@intFromPtr(out.ptr))) << 32) | @as(i64, @intCast(out.len));
}

fn failure(comptime fmt: []const u8, args: anytype) []const u8 {
    const msg = std.fmt.allocPrint(gpa, fmt, args) catch unreachable;
    return std.json.Stringify.valueAlloc(gpa, .{ .protocol = 2, .@"error" = msg }, .{}) catch unreachable;
}

const Pkg = struct { name: []const u8, sha256: []const u8 };

const Lock = struct {
    base: []const u8 = "",
    modes: std.ArrayList([]const u8) = .empty,
    pkgs: std.ArrayList(Pkg) = .empty,

    fn parse(text: []const u8) !Lock {
        var lock: Lock = .{};
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            var words = std.mem.tokenizeScalar(u8, raw, ' ');
            const kind = words.next() orelse continue;
            const first = words.next() orelse return error.BadLockLine;
            if (std.mem.eql(u8, kind, "base")) {
                lock.base = first;
            } else if (std.mem.eql(u8, kind, "mode")) {
                try lock.modes.append(gpa, first);
            } else if (std.mem.eql(u8, kind, "pkg")) {
                try lock.pkgs.append(gpa, .{ .name = first, .sha256 = words.next() orelse return error.BadLockLine });
            } else return error.BadLockLine;
        }
        return lock;
    }

    fn is(lock: Lock, mode: []const u8) bool {
        for (lock.modes.items) |m| if (std.mem.eql(u8, m, mode)) return true;
        return false;
    }
};

const ArchiveOut = struct {
    url: []const u8,
    sha256: ?[]const u8,
    integrity: ?[]const u8,
    format: []const u8 = "zip",
    strip_components: u32 = 1,
    dest: []const u8,
    normalize: ?bool,
};

const FileOut = struct { path: []const u8, contents: []const u8, executable: bool = false };

fn respond(input: []const u8) ![]const u8 {
    const request = (try std.json.parseFromSliceLeaky(std.json.Value, gpa, input, .{})).object;
    const lock = try Lock.parse(request.get("lockfile").?.object.get("contents").?.string);
    const kind = request.get("request").?.string;

    if (std.mem.eql(u8, kind, "check")) {
        if (lock.is("check-fails")) return failure("unpacked tree does not match the lock", .{});
        const entries = request.get("listing").?.array.items;
        for (lock.pkgs.items) |p| {
            const prefix = try std.fmt.allocPrint(gpa, "pkgs/{s}/", .{p.name});
            for (entries) |e| {
                if (std.mem.startsWith(u8, e.object.get("path").?.string, prefix)) break;
            } else return failure("nothing unpacked for {s}", .{p.name});
        }
        return "{\"protocol\":2,\"ok\":true}";
    }

    if (lock.is("error")) return failure("registry is down", .{});
    if (lock.is("endless")) return "{\"protocol\":2,\"fetch\":[]}";
    if (lock.is("file-url")) return "{\"protocol\":2,\"fetch\":[\"file:///etc/passwd\"]}";
    const round = request.get("round").?.integer;
    if (lock.is("too-many-urls")) {
        var urls: std.ArrayList([]const u8) = .empty;
        for (0..65) |i| try urls.append(gpa, try std.fmt.allocPrint(gpa, "{s}/u{d}", .{ lock.base, i }));
        return std.json.Stringify.valueAlloc(gpa, .{ .protocol = 2, .fetch = urls.items }, .{});
    }
    if (round == 0) {
        const index = try std.fmt.allocPrint(gpa, "{s}/index.json", .{lock.base});
        return std.json.Stringify.valueAlloc(gpa, .{ .protocol = 2, .fetch = &[_][]const u8{index} }, .{});
    }

    const response = request.get("responses").?.array.items[0].object;
    const status = response.get("status").?.integer;
    if (status != 200) return failure("index.json returned HTTP {d}", .{status});
    const index = (try std.json.parseFromSliceLeaky(std.json.Value, gpa, response.get("body").?.string, .{})).object;

    var out: std.Io.Writer.Allocating = .init(gpa);
    var jws: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .emit_null_optional_fields = false } };
    try jws.beginObject();
    try jws.objectField("protocol");
    try jws.write(2);
    try jws.objectField("store");
    try jws.beginObject();
    try jws.objectField("archives");
    try jws.beginArray();
    var names: std.ArrayList(u8) = .empty;
    for (lock.pkgs.items) |p| {
        try names.print(gpa, "{s}\n", .{p.name});
        const sri_prefix = "sha512-";
        const sha = if (!lock.is("unpinned-hash"))
            p.sha256
        else if (std.mem.startsWith(u8, p.sha256, sri_prefix)) blk: {
            const other = try gpa.dupe(u8, p.sha256);
            other[sri_prefix.len] = if (other[sri_prefix.len] == 'A') 'B' else 'A';
            break :blk other;
        } else blk: {
            const flipped = try gpa.dupe(u8, p.sha256);
            std.mem.reverse(u8, flipped);
            break :blk flipped;
        };
        const dest = if (lock.is("escape-dest"))
            "../escape"
        else
            try std.fmt.allocPrint(gpa, "pkgs/{s}", .{p.name});
        const integrity = std.mem.startsWith(u8, sha, sri_prefix);
        try jws.write(ArchiveOut{
            .url = index.get(p.name).?.string,
            .sha256 = if (integrity) null else sha,
            .integrity = if (integrity) sha else null,
            .dest = dest,
            .normalize = if (lock.is("normalize")) true else null,
        });
    }
    try jws.endArray();
    try jws.objectField("files");
    try jws.beginArray();
    try jws.write(FileOut{ .path = if (lock.is("escape-file")) "pkgs/../manifest.txt" else "manifest.txt", .contents = names.items, .executable = false });
    try jws.write(FileOut{ .path = "bin/list", .contents = "#!/bin/sh\ncat manifest.txt\n", .executable = true });
    if (lock.is("override")) try jws.write(FileOut{ .path = "pkgs/alpha/README", .contents = "overridden" });
    try jws.endArray();
    try jws.objectField("check");
    try jws.write(true);
    if (lock.is("writable")) {
        try jws.objectField("read_only");
        try jws.write(false);
    }
    try jws.endObject();
    try jws.endObject();
    return out.written();
}
