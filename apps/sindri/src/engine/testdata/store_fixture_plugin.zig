const std = @import("std");

const gpa = std.heap.wasm_allocator;

export fn sindri_alloc(len: i32) i32 {
    const buf = gpa.alloc(u8, @intCast(len)) catch unreachable;
    return @intCast(@intFromPtr(buf.ptr));
}

export fn sindri_plugin(_: i32, _: i32) i64 {
    return pack("{\"protocol\":1,\"capabilities\":{\"store\":4}}");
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
    return std.json.Stringify.valueAlloc(gpa, .{ .protocol = protocol, .@"error" = msg }, .{}) catch unreachable;
}

const protocol = 4;

const Kind = enum { hashed, checked, file, checked_file };

const Pkg = struct {
    name: []const u8,
    sha256: []const u8,
    kind: Kind = .hashed,

    fn isChecked(p: Pkg) bool {
        return p.kind == .checked or p.kind == .checked_file;
    }

    fn isFile(p: Pkg) bool {
        return p.kind == .file or p.kind == .checked_file;
    }

    fn dest(p: Pkg) ![]const u8 {
        return if (p.isFile()) std.fmt.allocPrint(gpa, "files/{s}", .{p.name}) else std.fmt.allocPrint(gpa, "pkgs/{s}", .{p.name});
    }
};

const Lock = struct {
    base: []const u8 = "",
    modes: std.ArrayList([]const u8) = .empty,
    pkgs: std.ArrayList(Pkg) = .empty,

    fn parse(lock: *Lock, text: []const u8) !void {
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
                const pin = words.next() orelse return error.BadLockLine;
                const pkg_kind: Kind = if (words.next()) |k| (std.meta.stringToEnum(Kind, k) orelse return error.BadLockLine) else .hashed;
                try lock.pkgs.append(gpa, .{ .name = first, .sha256 = pin, .kind = pkg_kind });
            } else return error.BadLockLine;
        }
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
    checked: ?[]const u8,
    format: []const u8 = "zip",
    strip_components: u32 = 1,
    dest: []const u8,
    normalize: ?bool,
};

const FileOut = struct { path: []const u8, contents: []const u8, executable: bool = false };

fn respond(input: []const u8) ![]const u8 {
    const request = (try std.json.parseFromSliceLeaky(std.json.Value, gpa, input, .{})).object;
    var lock: Lock = .{};
    var paths: std.ArrayList(u8) = .empty;
    for (request.get("lockfiles").?.array.items) |lf| {
        try lock.parse(lf.object.get("contents").?.string);
        try paths.print(gpa, "{s}\n", .{lf.object.get("path").?.string});
    }
    const kind = request.get("request").?.string;

    if (std.mem.eql(u8, kind, "check")) {
        if (lock.is("check-fails")) return failure("unpacked tree does not match the lock", .{});
        const entries = request.get("listing").?.array.items;
        var verified: std.ArrayList([]const u8) = .empty;
        for (lock.pkgs.items) |p| {
            const dest = try p.dest();
            const prefix = try std.fmt.allocPrint(gpa, "{s}/", .{dest});
            for (entries) |e| {
                const path = e.object.get("path").?.string;
                if (std.mem.eql(u8, path, dest) or std.mem.startsWith(u8, path, prefix)) break;
            } else return failure("nothing unpacked for {s}", .{p.name});
            if (p.isChecked() and !lock.is("unverified")) try verified.append(gpa, dest);
        }
        return std.json.Stringify.valueAlloc(gpa, .{ .protocol = protocol, .ok = true, .verified = verified.items }, .{});
    }

    if (lock.is("error")) return failure("registry is down", .{});
    if (lock.is("endless")) return "{\"protocol\":4,\"fetch\":[]}";
    if (lock.is("file-url")) return "{\"protocol\":4,\"fetch\":[\"file:///etc/passwd\"]}";
    const round = request.get("round").?.integer;
    if (lock.is("too-many-urls")) {
        var urls: std.ArrayList([]const u8) = .empty;
        for (0..65) |i| try urls.append(gpa, try std.fmt.allocPrint(gpa, "{s}/u{d}", .{ lock.base, i }));
        return std.json.Stringify.valueAlloc(gpa, .{ .protocol = protocol, .fetch = urls.items }, .{});
    }
    if (round == 0) {
        const index = try std.fmt.allocPrint(gpa, "{s}/index.json", .{lock.base});
        return std.json.Stringify.valueAlloc(gpa, .{ .protocol = protocol, .fetch = &[_][]const u8{index} }, .{});
    }

    const response = request.get("responses").?.array.items[0].object;
    const status = response.get("status").?.integer;
    if (status != 200) return failure("index.json returned HTTP {d}", .{status});
    const index = (try std.json.parseFromSliceLeaky(std.json.Value, gpa, response.get("body").?.string, .{})).object;

    var out: std.Io.Writer.Allocating = .init(gpa);
    var jws: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .emit_null_optional_fields = false } };
    try jws.beginObject();
    try jws.objectField("protocol");
    try jws.write(protocol);
    try jws.objectField("store");
    try jws.beginObject();
    try jws.objectField("archives");
    try jws.beginArray();
    var names: std.ArrayList(u8) = .empty;
    var inside: std.ArrayList([]const u8) = .empty;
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
        const dest = if (lock.is("escape-dest")) "../escape" else try p.dest();
        const integrity = !p.isChecked() and std.mem.startsWith(u8, sha, sri_prefix);
        try jws.write(ArchiveOut{
            .url = index.get(p.name).?.string,
            .sha256 = if (integrity or p.isChecked()) null else sha,
            .integrity = if (integrity) sha else null,
            .checked = if (p.isChecked()) sha else null,
            .format = if (p.isFile()) "file" else "zip",
            .strip_components = if (p.isFile()) @intFromBool(lock.is("file-strip")) else 1,
            .dest = dest,
            .normalize = if (lock.is("normalize") or (p.isFile() and lock.is("file-normalize"))) true else null,
        });
        if (p.isFile() and lock.is("file-inside")) try inside.append(gpa, try std.fmt.allocPrint(gpa, "{s}/x", .{dest}));
    }
    try jws.endArray();
    try jws.objectField("files");
    try jws.beginArray();
    try jws.write(FileOut{ .path = if (lock.is("escape-file")) "pkgs/../manifest.txt" else "manifest.txt", .contents = names.items, .executable = false });
    try jws.write(FileOut{ .path = "bin/list", .contents = "#!/bin/sh\ncat manifest.txt\n", .executable = true });
    if (lock.is("override")) try jws.write(FileOut{ .path = "pkgs/alpha/README", .contents = "overridden" });
    if (lock.is("list-lockfiles")) try jws.write(FileOut{ .path = "lockfiles.txt", .contents = paths.items });
    for (inside.items) |path| try jws.write(FileOut{ .path = path, .contents = "x" });
    try jws.endArray();
    try jws.objectField("check");
    try jws.write(!lock.is("no-check"));
    if (lock.is("writable")) {
        try jws.objectField("read_only");
        try jws.write(false);
    }
    try jws.endObject();
    try jws.endObject();
    return out.written();
}
