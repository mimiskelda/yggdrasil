const std = @import("std");
const Allocator = std.mem.Allocator;
const sdk = @import("sindri_plugin");

pub const panic = sdk.wasm.panic;

comptime {
    sdk.wasm.exportPlugin("store fixture", .{ .plugin = plugin, .store = store });
}

fn plugin(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    return sdk.reply.handshake(a, input, .{ .store = protocol });
}

fn store(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    return respond(a, input) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => failure(a, "fixture: {s}", .{@errorName(err)}),
    };
}

fn failure(a: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error![]const u8 {
    return sdk.reply.json(a, .{ .protocol = protocol, .@"error" = try std.fmt.allocPrint(a, fmt, args) });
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

    fn dest(p: Pkg, a: Allocator) Allocator.Error![]const u8 {
        return if (p.isFile()) std.fmt.allocPrint(a, "files/{s}", .{p.name}) else std.fmt.allocPrint(a, "pkgs/{s}", .{p.name});
    }
};

const Lock = struct {
    base: []const u8 = "",
    modes: std.ArrayList([]const u8) = .empty,
    pkgs: std.ArrayList(Pkg) = .empty,

    fn parse(lock: *Lock, a: Allocator, text: []const u8) !void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            var words = std.mem.tokenizeScalar(u8, raw, ' ');
            const kind = words.next() orelse continue;
            const first = words.next() orelse return error.BadLockLine;
            if (std.mem.eql(u8, kind, "base")) {
                lock.base = first;
            } else if (std.mem.eql(u8, kind, "mode")) {
                try lock.modes.append(a, first);
            } else if (std.mem.eql(u8, kind, "pkg")) {
                const pin = words.next() orelse return error.BadLockLine;
                const pkg_kind: Kind = if (words.next()) |k| (std.meta.stringToEnum(Kind, k) orelse return error.BadLockLine) else .hashed;
                try lock.pkgs.append(a, .{ .name = first, .sha256 = pin, .kind = pkg_kind });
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

fn respond(a: Allocator, input: []const u8) ![]const u8 {
    const request = (try std.json.parseFromSliceLeaky(std.json.Value, a, input, .{})).object;
    var lock: Lock = .{};
    var paths: std.ArrayList(u8) = .empty;
    for (request.get("lockfiles").?.array.items) |lf| {
        try lock.parse(a, lf.object.get("contents").?.string);
        try paths.print(a, "{s}\n", .{lf.object.get("path").?.string});
    }
    const kind = request.get("request").?.string;

    if (std.mem.eql(u8, kind, "check")) {
        if (lock.is("check-fails")) return failure(a, "unpacked tree does not match the lock", .{});
        const entries = request.get("listing").?.array.items;
        var verified: std.ArrayList([]const u8) = .empty;
        for (lock.pkgs.items) |p| {
            const dest = try p.dest(a);
            const prefix = try std.fmt.allocPrint(a, "{s}/", .{dest});
            for (entries) |e| {
                const path = e.object.get("path").?.string;
                if (std.mem.eql(u8, path, dest) or std.mem.startsWith(u8, path, prefix)) break;
            } else return failure(a, "nothing unpacked for {s}", .{p.name});
            if (p.isChecked() and !lock.is("unverified")) try verified.append(a, dest);
        }
        return sdk.reply.json(a, .{ .protocol = protocol, .ok = true, .verified = verified.items });
    }

    if (lock.is("error")) return failure(a, "registry is down", .{});
    if (lock.is("endless")) return sdk.reply.json(a, .{ .protocol = protocol, .fetch = &[_][]const u8{} });
    if (lock.is("file-url")) return sdk.reply.json(a, .{ .protocol = protocol, .fetch = &[_][]const u8{"file:///etc/passwd"} });
    const round = request.get("round").?.integer;
    if (lock.is("too-many-urls")) {
        var urls: std.ArrayList([]const u8) = .empty;
        for (0..65) |i| try urls.append(a, try std.fmt.allocPrint(a, "{s}/u{d}", .{ lock.base, i }));
        return sdk.reply.json(a, .{ .protocol = protocol, .fetch = urls.items });
    }
    if (round == 0) {
        const index = try std.fmt.allocPrint(a, "{s}/index.json", .{lock.base});
        return sdk.reply.json(a, .{ .protocol = protocol, .fetch = &[_][]const u8{index} });
    }

    const response = request.get("responses").?.array.items[0].object;
    const status = response.get("status").?.integer;
    if (status != 200) return failure(a, "index.json returned HTTP {d}", .{status});
    const index = (try std.json.parseFromSliceLeaky(std.json.Value, a, response.get("body").?.string, .{})).object;

    var out: std.Io.Writer.Allocating = .init(a);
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
        try names.print(a, "{s}\n", .{p.name});
        const sri_prefix = "sha512-";
        const sha = if (!lock.is("unpinned-hash"))
            p.sha256
        else if (std.mem.startsWith(u8, p.sha256, sri_prefix)) blk: {
            const other = try a.dupe(u8, p.sha256);
            other[sri_prefix.len] = if (other[sri_prefix.len] == 'A') 'B' else 'A';
            break :blk other;
        } else blk: {
            const flipped = try a.dupe(u8, p.sha256);
            std.mem.reverse(u8, flipped);
            break :blk flipped;
        };
        const dest = if (lock.is("escape-dest")) "../escape" else try p.dest(a);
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
        if (p.isFile() and lock.is("file-inside")) try inside.append(a, try std.fmt.allocPrint(a, "{s}/x", .{dest}));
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
