const std = @import("std");
const Allocator = std.mem.Allocator;
const go_sum = @import("go_sum.zig");
const module_path = @import("module_path.zig");

pub const protocol_version = 3;
pub const proxy = "https://proxy.golang.org";

pub const Lockfile = struct {
    path: []const u8,
    contents: []const u8,
};

pub const Entry = struct {
    path: []const u8,
    sha256: []const u8,
    executable: bool = false,
};

const Request = struct {
    protocol: i64,
    request: []const u8,
    store: []const u8 = "",
    lockfiles: []const Lockfile,
    round: i64 = 0,
    listing: []const Entry = &.{},
};

pub const Module = struct {
    module: []const u8,
    version: []const u8,
    kind: go_sum.Kind,
    hash: []const u8,
    lockfile: []const u8,
    line: usize,

    fn label(m: Module, a: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{s} {s}{s}", .{ m.module, m.version, if (m.kind == .mod) "/go.mod" else "" });
    }
};

pub const Archive = struct {
    url: []const u8,
    checked: []const u8,
    format: []const u8,
    strip_components: ?usize = null,
    dest: []const u8,
};

pub const File = struct {
    path: []const u8,
    contents: []const u8,
};

pub const Plan = struct {
    archives: []const Archive,
    files: []const File,
};

pub const Error = error{ InvalidInput, OutOfMemory };

pub fn respond(a: Allocator, input: []const u8) Allocator.Error![]const u8 {
    var message: []const u8 = "";
    return reply(a, input, &message) catch |err| switch (err) {
        error.InvalidInput => failure(a, message),
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn reply(a: Allocator, input: []const u8, message: *[]const u8) Error![]const u8 {
    const request = std.json.parseFromSliceLeaky(Request, a, input, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(a, message, "malformed store request: {s}", .{@errorName(err)}),
    };
    if (request.protocol != protocol_version) return fail(a, message, "unsupported store protocol {d}", .{request.protocol});
    const modules = try collect(a, request.lockfiles, message);
    if (std.mem.eql(u8, request.request, "check")) {
        const verified = try verify(a, modules, request.listing, message);
        return json(a, .{ .protocol = protocol_version, .ok = true, .verified = verified });
    }
    if (!std.mem.eql(u8, request.request, "store")) return fail(a, message, "unknown store request \"{s}\"", .{request.request});
    if (request.round != 0) return fail(a, message, "unexpected store round {d}: the Go module store fetches nothing", .{request.round});
    const p = try plan(a, modules);
    return json(a, .{ .protocol = protocol_version, .store = .{ .archives = p.archives, .files = p.files, .check = true } });
}

pub fn collect(a: Allocator, lockfiles: []const Lockfile, message: *[]const u8) Error![]const Module {
    var all: std.ArrayList(Module) = .empty;
    for (lockfiles) |lf| {
        const pins = try go_sum.parse(a, lf.path, lf.contents, message);
        for (pins) |p| try all.append(a, .{ .module = p.module, .version = p.version, .kind = p.kind, .hash = p.hash, .lockfile = lf.path, .line = p.line });
    }
    std.mem.sort(Module, all.items, {}, lessThan);
    var out: std.ArrayList(Module) = .empty;
    for (all.items) |m| {
        if (out.items.len > 0) {
            const prev = out.items[out.items.len - 1];
            if (sameKey(prev, m)) {
                if (!std.mem.eql(u8, prev.hash, m.hash))
                    return fail(a, message, "{s}: {s}:{d} pins {s} but {s}:{d} pins {s}", .{ try m.label(a), prev.lockfile, prev.line, prev.hash, m.lockfile, m.line, m.hash });
                continue;
            }
        }
        if (m.kind == .zip) {
            const n = module_path.elements(m.module);
            if (n > module_path.max_elements)
                return fail(a, message, "module {s} has {d} path elements; a store archive strips at most {d}", .{ m.module, n, module_path.max_elements });
        }
        try out.append(a, m);
    }
    return out.items;
}

fn lessThan(_: void, x: Module, y: Module) bool {
    switch (std.mem.order(u8, x.module, y.module)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    switch (std.mem.order(u8, x.version, y.version)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    return @backingInt(x.kind) < @backingInt(y.kind);
}

fn sameKey(x: Module, y: Module) bool {
    return x.kind == y.kind and std.mem.eql(u8, x.module, y.module) and std.mem.eql(u8, x.version, y.version);
}

const Escaped = struct { module: []const u8, version: []const u8 };

fn escaped(a: Allocator, m: Module) Allocator.Error!Escaped {
    return .{ .module = try module_path.escape(a, m.module), .version = try module_path.escape(a, m.version) };
}

pub fn dest(a: Allocator, m: Module) Allocator.Error![]const u8 {
    const e = try escaped(a, m);
    return switch (m.kind) {
        .mod => std.fmt.allocPrint(a, "cache/download/{s}/@v/{s}.mod", .{ e.module, e.version }),
        .zip => std.fmt.allocPrint(a, "{s}@{s}", .{ e.module, e.version }),
    };
}

pub fn plan(a: Allocator, modules: []const Module) Allocator.Error!Plan {
    const archives = try a.alloc(Archive, modules.len);
    const files = try a.alloc(File, modules.len);
    for (modules, archives, files) |m, *archive, *file| {
        const e = try escaped(a, m);
        switch (m.kind) {
            .mod => {
                archive.* = .{
                    .url = try std.fmt.allocPrint(a, "{s}/{s}/@v/{s}.mod", .{ proxy, e.module, e.version }),
                    .checked = m.hash,
                    .format = "file",
                    .dest = try dest(a, m),
                };
                file.* = .{
                    .path = try std.fmt.allocPrint(a, "cache/download/{s}/@v/{s}.info", .{ e.module, e.version }),
                    .contents = try std.fmt.allocPrint(a, "{{\"Version\":\"{s}\",\"Time\":\"0001-01-01T00:00:00Z\"}}", .{m.version}),
                };
            },
            .zip => {
                archive.* = .{
                    .url = try std.fmt.allocPrint(a, "{s}/{s}/@v/{s}.zip", .{ proxy, e.module, e.version }),
                    .checked = m.hash,
                    .format = "zip",
                    .strip_components = module_path.elements(m.module),
                    .dest = try dest(a, m),
                };
                file.* = .{
                    .path = try std.fmt.allocPrint(a, "cache/download/{s}/@v/{s}.ziphash", .{ e.module, e.version }),
                    .contents = m.hash,
                };
            },
        }
    }
    return .{ .archives = archives, .files = files };
}

pub fn verify(a: Allocator, modules: []const Module, listing: []const Entry, message: *[]const u8) Error![]const []const u8 {
    const sorted = try a.dupe(Entry, listing);
    std.mem.sort(Entry, sorted, {}, entryLessThan);
    const verified = try a.alloc([]const u8, modules.len);
    for (modules, verified) |m, *v| {
        const d = try dest(a, m);
        var files: std.ArrayList(Entry) = .empty;
        switch (m.kind) {
            .mod => {
                const i = lowerBound(sorted, d);
                if (i == sorted.len or !std.mem.eql(u8, sorted[i].path, d))
                    return fail(a, message, "{s}: the store has no {s}", .{ try m.label(a), d });
                try files.append(a, .{ .path = "go.mod", .sha256 = try sha256Hex(a, sorted[i], message) });
            },
            .zip => {
                const prefix = try std.fmt.allocPrint(a, "{s}/", .{d});
                var i = lowerBound(sorted, prefix);
                while (i < sorted.len and std.mem.startsWith(u8, sorted[i].path, prefix)) : (i += 1) {
                    if (std.mem.findScalar(u8, sorted[i].path, '\n') != null)
                        return fail(a, message, "{s}: the store's {s} has a file whose name contains a newline: \"{f}\"", .{ try m.label(a), d, std.zig.fmtString(sorted[i].path) });
                    const name = try std.fmt.allocPrint(a, "{s}@{s}/{s}", .{ m.module, m.version, sorted[i].path[prefix.len..] });
                    try files.append(a, .{ .path = name, .sha256 = try sha256Hex(a, sorted[i], message) });
                }
            },
        }
        const actual = try hash1(a, files.items);
        if (!std.mem.eql(u8, actual, m.hash))
            return fail(a, message, "{s}: {s}:{d} pins {s} but the store's {s} hashes to {s}", .{ try m.label(a), m.lockfile, m.line, m.hash, d, actual });
        v.* = d;
    }
    for (sorted) |e| {
        if (std.mem.findScalar(u8, e.path, '\n') != null)
            return fail(a, message, "store listing: a file name contains a newline: \"{f}\"", .{std.zig.fmtString(e.path)});
    }
    return verified;
}

fn entryLessThan(_: void, x: Entry, y: Entry) bool {
    return std.mem.lessThan(u8, x.path, y.path);
}

fn lowerBound(sorted: []const Entry, key: []const u8) usize {
    var lo: usize = 0;
    var hi: usize = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.lessThan(u8, sorted[mid].path, key)) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn sha256Hex(a: Allocator, e: Entry, message: *[]const u8) Error![]const u8 {
    const sha = try std.ascii.allocLowerString(a, e.sha256);
    if (sha.len != 64) return fail(a, message, "store listing: invalid sha256 \"{s}\" for {s}", .{ e.sha256, e.path });
    for (sha) |c| {
        if (!std.ascii.isHex(c)) return fail(a, message, "store listing: invalid sha256 \"{s}\" for {s}", .{ e.sha256, e.path });
    }
    return sha;
}

pub fn hash1(a: Allocator, files: []Entry) Allocator.Error![]const u8 {
    std.mem.sort(Entry, files, {}, entryLessThan);
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    for (files) |f| {
        sha.update(f.sha256);
        sha.update("  ");
        sha.update(f.path);
        sha.update("\n");
    }
    const digest = sha.finalResult();
    const encoder = std.base64.standard.Encoder;
    const out = try a.alloc(u8, 3 + encoder.calcSize(digest.len));
    @memcpy(out[0..3], "h1:");
    _ = encoder.encode(out[3..], &digest);
    return out;
}

fn fail(a: Allocator, message: *[]const u8, comptime fmt: []const u8, args: anytype) Error {
    message.* = try std.fmt.allocPrint(a, fmt, args);
    return error.InvalidInput;
}

fn json(a: Allocator, value: anytype) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .emit_null_optional_fields = false } };
    jws.write(value) catch return error.OutOfMemory;
    return out.written();
}

pub fn failure(a: Allocator, message: []const u8) Allocator.Error![]const u8 {
    return json(a, .{ .protocol = protocol_version, .@"error" = message });
}
