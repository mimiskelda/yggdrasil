const std = @import("std");
const Allocator = std.mem.Allocator;

pub const default_registry = "https://registry.npmjs.org";

pub const ParseError = error{
    InvalidLockfile,
    UnsupportedLockfileVersion,
    UnsupportedDependency,
    OutOfMemory,
};

pub const Package = struct {
    name: []const u8,
    version: []const u8,
    url: []const u8,
    sri: []const u8,
    integrity: [64]u8,
    os: []const []const u8,
    cpu: []const []const u8,
    cache_folder: []const u8,
};

pub fn parse(a: Allocator, bytes: []const u8, registry: []const u8, message: *[]const u8) ParseError![]const Package {
    const root = try parseDocument(a, bytes, message);
    const packages = root.get("packages") orelse
        return fail(a, message, error.InvalidLockfile, "missing \"packages\"", .{});
    if (packages != .object) return fail(a, message, error.InvalidLockfile, "\"packages\" is not an object", .{});

    const reg = std.mem.trimEnd(u8, registry, "/");
    var list: std.ArrayList(Package) = .empty;
    var by_id: std.StringHashMapUnmanaged(usize) = .empty;

    var it = packages.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const pkg = try parseEntry(a, key, entry.value_ptr.*, reg, message) orelse continue;
        const id = entry.value_ptr.array.items[0].string;
        const gop = try by_id.getOrPut(a, id);
        if (gop.found_existing) {
            if (!std.mem.eql(u8, &list.items[gop.value_ptr.*].integrity, &pkg.integrity))
                return fail(a, message, error.InvalidLockfile, "package \"{s}\": conflicting integrity for \"{s}\"", .{ key, id });
            continue;
        }
        gop.value_ptr.* = list.items.len;
        try list.append(a, pkg);
    }

    std.mem.sort(Package, list.items, {}, struct {
        fn lessThan(_: void, lhs: Package, rhs: Package) bool {
            return std.mem.order(u8, lhs.cache_folder, rhs.cache_folder) == .lt;
        }
    }.lessThan);
    return list.items;
}

pub fn parseDocument(a: Allocator, bytes: []const u8, message: *[]const u8) ParseError!std.json.ObjectMap {
    const json = try stripTrailingCommas(a, bytes);
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(a, message, error.InvalidLockfile, "not valid JSON ({s})", .{@errorName(err)}),
    };
    if (root != .object) return fail(a, message, error.InvalidLockfile, "top level is not an object", .{});

    const version = root.object.get("lockfileVersion") orelse
        return fail(a, message, error.InvalidLockfile, "missing \"lockfileVersion\"", .{});
    if (version != .integer) return fail(a, message, error.InvalidLockfile, "\"lockfileVersion\" is not an integer", .{});
    if (version.integer != 1 and version.integer != 2)
        return fail(a, message, error.UnsupportedLockfileVersion, "unsupported lockfileVersion {d} (expected 1 or 2)", .{version.integer});
    return root.object;
}

pub const Workspace = struct {
    fingerprint: u64,
    deps: std.ArrayList([]const u8) = .empty,
};

pub const Name = struct {
    fingerprint: u64 = 0,
    deps: std.ArrayList([]const u8) = .empty,
    links: std.ArrayList([]const u8) = .empty,
};

pub const Graph = struct {
    top: std.StringArrayHashMapUnmanaged(u64) = .empty,
    workspaces: std.StringArrayHashMapUnmanaged(Workspace) = .empty,
    workspace_by_name: std.StringHashMapUnmanaged([]const u8) = .empty,
    names: std.StringHashMapUnmanaged(Name) = .empty,
};

const workspace_dep_fields = [_][]const u8{ "dependencies", "devDependencies", "optionalDependencies", "peerDependencies" };
const package_dep_fields = [_][]const u8{ "dependencies", "optionalDependencies", "peerDependencies" };

pub fn parseGraph(a: Allocator, bytes: []const u8, message: *[]const u8) ParseError!Graph {
    const root = try parseDocument(a, bytes, message);
    var graph: Graph = .{};
    var it = root.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        if (std.mem.eql(u8, key, "workspaces") or std.mem.eql(u8, key, "packages")) continue;
        try graph.top.put(a, key, jsonFingerprint(e.value_ptr.*));
    }

    const workspaces = root.get("workspaces") orelse
        return fail(a, message, error.InvalidLockfile, "missing \"workspaces\"", .{});
    if (workspaces != .object) return fail(a, message, error.InvalidLockfile, "\"workspaces\" is not an object", .{});
    var wit = workspaces.object.iterator();
    while (wit.next()) |e| {
        const path = e.key_ptr.*;
        const v = e.value_ptr.*;
        if (v != .object) return fail(a, message, error.InvalidLockfile, "workspace \"{s}\" is not an object", .{path});
        var ws: Workspace = .{ .fingerprint = jsonFingerprint(v) };
        try appendDepNames(a, &ws.deps, v.object, &workspace_dep_fields, message, path);
        try graph.workspaces.put(a, path, ws);
        if (v.object.get("name")) |n| {
            if (n == .string) try graph.workspace_by_name.put(a, n.string, path);
        }
    }

    const packages = root.get("packages") orelse
        return fail(a, message, error.InvalidLockfile, "missing \"packages\"", .{});
    if (packages != .object) return fail(a, message, error.InvalidLockfile, "\"packages\" is not an object", .{});
    var pit = packages.object.iterator();
    while (pit.next()) |e| {
        const key = e.key_ptr.*;
        const v = e.value_ptr.*;
        if (v != .array or v.array.items.len == 0 or v.array.items[0] != .string)
            return fail(a, message, error.InvalidLockfile, "package \"{s}\": expected an array starting with \"<name>@<version>\"", .{key});
        const gop = try graph.names.getOrPut(a, installedName(key));
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const group = gop.value_ptr;
        var eh = Hasher.init(0);
        hashBytes(&eh, key);
        hashJson(&eh, v);
        group.fingerprint +%= eh.final();

        const id = v.array.items[0].string;
        if (id.len > 1) {
            if (std.mem.findScalarLast(u8, id[1..], '@')) |at| {
                const resolution = id[at + 2 ..];
                if (std.mem.startsWith(u8, resolution, "workspace:"))
                    try group.links.append(a, resolution["workspace:".len..]);
            }
        }
        for (v.array.items[1..]) |item| {
            if (item != .object) continue;
            try appendDepNames(a, &group.deps, item.object, &package_dep_fields, message, key);
            break;
        }
    }
    return graph;
}

fn appendDepNames(a: Allocator, out: *std.ArrayList([]const u8), obj: std.json.ObjectMap, fields: []const []const u8, message: *[]const u8, what: []const u8) ParseError!void {
    for (fields) |field| {
        const v = obj.get(field) orelse continue;
        if (v != .object) return fail(a, message, error.InvalidLockfile, "\"{s}\": \"{s}\" is not an object", .{ what, field });
        for (v.object.keys()) |name| try out.append(a, name);
    }
}

pub fn installedName(key: []const u8) []const u8 {
    const last = std.mem.findScalarLast(u8, key, '/') orelse return key;
    const before = key[0..last];
    const prev = if (std.mem.findScalarLast(u8, before, '/')) |i| i + 1 else 0;
    if (prev < before.len and before[prev] == '@') return key[prev..];
    return key[last + 1 ..];
}

const Hasher = std.hash.Wyhash;

fn hashBytes(h: *Hasher, bytes: []const u8) void {
    hashLen(h, bytes.len);
    h.update(bytes);
}

fn hashLen(h: *Hasher, n: usize) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, n, .little);
    h.update(&buf);
}

fn hashJson(h: *Hasher, v: std.json.Value) void {
    switch (v) {
        .null => h.update("n"),
        .bool => |b| h.update(&.{ 'b', @intFromBool(b) }),
        .integer => |n| {
            h.update("i");
            var buf: [8]u8 = undefined;
            std.mem.writeInt(i64, &buf, n, .little);
            h.update(&buf);
        },
        .float => |f| {
            h.update("f");
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, @bitCast(f), .little);
            h.update(&buf);
        },
        .number_string => |s| {
            h.update("d");
            hashBytes(h, s);
        },
        .string => |s| {
            h.update("s");
            hashBytes(h, s);
        },
        .array => |arr| {
            h.update("a");
            hashLen(h, arr.items.len);
            for (arr.items) |item| hashJson(h, item);
        },
        .object => |obj| {
            h.update("o");
            hashLen(h, obj.count());
            var sum: u64 = 0;
            var it = obj.iterator();
            while (it.next()) |e| {
                var eh = Hasher.init(0);
                hashBytes(&eh, e.key_ptr.*);
                hashJson(&eh, e.value_ptr.*);
                sum +%= eh.final();
            }
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, sum, .little);
            h.update(&buf);
        },
    }
}

pub fn jsonFingerprint(v: std.json.Value) u64 {
    var h = Hasher.init(0);
    hashJson(&h, v);
    return h.final();
}

fn parseEntry(a: Allocator, key: []const u8, value: std.json.Value, registry: []const u8, message: *[]const u8) ParseError!?Package {
    if (value != .array or value.array.items.len == 0 or value.array.items[0] != .string)
        return fail(a, message, error.InvalidLockfile, "package \"{s}\": expected an array starting with \"<name>@<version>\"", .{key});
    const items = value.array.items;
    const id = items[0].string;

    const at = if (id.len > 1) std.mem.findScalarLast(u8, id[1..], '@') else null;
    if (at == null) return fail(a, message, error.InvalidLockfile, "package \"{s}\": id \"{s}\" has no \"@<version>\"", .{ key, id });
    const name = id[0 .. at.? + 1];
    const resolution = id[at.? + 2 ..];

    for ([_][]const u8{ "workspace:", "link:", "file:", "root:" }) |p| {
        if (std.mem.startsWith(u8, resolution, p)) return null;
    }
    const remote = [_][]const u8{ "github:", "git+", "git:", "http:", "https:" };
    for (remote) |p| {
        if (std.mem.startsWith(u8, resolution, p))
            return fail(a, message, error.UnsupportedDependency, "package \"{s}\": git and tarball-URL dependencies are not supported", .{key});
    }
    if (std.mem.find(u8, resolution, "://") != null)
        return fail(a, message, error.UnsupportedDependency, "package \"{s}\": git and tarball-URL dependencies are not supported", .{key});

    if (!validName(name)) return fail(a, message, error.InvalidLockfile, "package \"{s}\": invalid package name \"{s}\"", .{ key, name });
    const ver = Version.parse(resolution) orelse
        return fail(a, message, error.InvalidLockfile, "package \"{s}\": invalid version \"{s}\"", .{ key, resolution });

    if (items.len != 4 or items[1] != .string or items[2] != .object or items[3] != .string)
        return fail(a, message, error.InvalidLockfile, "package \"{s}\": expected [id, url, meta, integrity]", .{key});

    const url = if (items[1].string.len == 0) blk: {
        const base = if (std.mem.findScalar(u8, name, '/')) |slash| name[slash + 1 ..] else name;
        break :blk try std.fmt.allocPrint(a, "{s}/{s}/-/{s}-{s}.tgz", .{ registry, name, base, resolution });
    } else items[1].string;

    const integrity = decodeIntegrity(items[3].string) orelse
        return fail(a, message, error.InvalidLockfile, "package \"{s}\": integrity must be \"sha512-<base64 of 64 bytes>\"", .{key});

    const meta = items[2].object;
    const os = try platformList(a, meta.get("os")) orelse
        return fail(a, message, error.InvalidLockfile, "package \"{s}\": \"os\" must be a string or an array of strings", .{key});
    const cpu = try platformList(a, meta.get("cpu")) orelse
        return fail(a, message, error.InvalidLockfile, "package \"{s}\": \"cpu\" must be a string or an array of strings", .{key});

    var folder_buf: [512]u8 = undefined;
    const folder = ver.folderName(&folder_buf, name) catch
        return fail(a, message, error.InvalidLockfile, "package \"{s}\": name too long", .{key});

    return .{
        .name = name,
        .version = resolution,
        .url = url,
        .sri = items[3].string,
        .integrity = integrity,
        .os = os,
        .cpu = cpu,
        .cache_folder = try a.dupe(u8, folder),
    };
}

fn fail(a: Allocator, message: *[]const u8, err: ParseError, comptime fmt: []const u8, args: anytype) ParseError {
    message.* = try std.fmt.allocPrint(a, fmt, args);
    return err;
}

fn validName(name: []const u8) bool {
    var segs = std.mem.splitScalar(u8, name, '/');
    var n: usize = 0;
    while (segs.next()) |seg| : (n += 1) {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
        for (seg) |c| if (c < 0x21 or c == 0x7f or c == '\\') return false;
    }
    return if (name[0] == '@') n == 2 else n == 1;
}

fn decodeIntegrity(s: []const u8) ?[64]u8 {
    const prefix = "sha512-";
    if (!std.mem.startsWith(u8, s, prefix)) return null;
    const b64 = s[prefix.len..];
    const dec = std.base64.standard.Decoder;
    const size = dec.calcSizeForSlice(b64) catch return null;
    if (size != 64) return null;
    var out: [64]u8 = undefined;
    dec.decode(&out, b64) catch return null;
    return out;
}

fn platformList(a: Allocator, v: ?std.json.Value) Allocator.Error!?[]const []const u8 {
    const value = v orelse return &.{};
    switch (value) {
        .string => |s| {
            const one = try a.alloc([]const u8, 1);
            one[0] = s;
            return one;
        },
        .array => |arr| {
            const out = try a.alloc([]const u8, arr.items.len);
            for (arr.items, out) |item, *o| {
                if (item != .string) return null;
                o.* = item.string;
            }
            return out;
        },
        else => return null,
    }
}

pub fn stripTrailingCommas(a: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    const out = try a.alloc(u8, bytes.len);
    var n: usize = 0;
    var in_string = false;
    var escaped = false;
    for (bytes, 0..) |c, i| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
        } else if (c == '"') {
            in_string = true;
        } else if (c == ',') {
            var j = i + 1;
            while (j < bytes.len and std.mem.findScalar(u8, " \t\r\n", bytes[j]) != null) j += 1;
            if (j < bytes.len and (bytes[j] == '}' or bytes[j] == ']')) continue;
        }
        out[n] = c;
        n += 1;
    }
    return out[0..n];
}

const Version = struct {
    major: u64,
    minor: u64,
    patch: u64,
    pre: ?[]const u8,
    build: ?[]const u8,

    fn parse(s: []const u8) ?Version {
        const plus = std.mem.findScalar(u8, s, '+');
        const core_pre = s[0 .. plus orelse s.len];
        const build = if (plus) |p| s[p + 1 ..] else null;
        const dash = std.mem.findScalar(u8, core_pre, '-');
        const core = core_pre[0 .. dash orelse core_pre.len];
        const pre = if (dash) |d| core_pre[d + 1 ..] else null;
        if (pre) |p| if (!validTag(p)) return null;
        if (build) |b| if (!validTag(b)) return null;

        var parts = std.mem.splitScalar(u8, core, '.');
        var nums: [3]u64 = undefined;
        for (&nums) |*num| {
            const digits = parts.next() orelse return null;
            if (digits.len == 0 or (digits.len > 1 and digits[0] == '0')) return null;
            for (digits) |c| if (!std.ascii.isDigit(c)) return null;
            num.* = std.fmt.parseInt(u64, digits, 10) catch return null;
        }
        if (parts.next() != null) return null;
        return .{ .major = nums[0], .minor = nums[1], .patch = nums[2], .pre = pre, .build = build };
    }

    fn validTag(tag: []const u8) bool {
        if (tag.len == 0) return false;
        for (tag) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.') return false;
        return true;
    }

    fn folderName(v: Version, buf: []u8, name: []const u8) error{NoSpaceLeft}![]const u8 {
        var w: std.Io.Writer = .fixed(buf);
        w.print("{s}@{d}.{d}.{d}", .{ name, v.major, v.minor, v.patch }) catch return error.NoSpaceLeft;
        if (v.pre) |p| w.print("-{x:0>16}", .{wyhash11(0, p)}) catch return error.NoSpaceLeft;
        if (v.build) |b| w.print("+{X:0>16}", .{wyhash11(0, b)}) catch return error.NoSpaceLeft;
        w.writeAll("@@@1") catch return error.NoSpaceLeft;
        return w.buffered();
    }
};

pub fn cacheFolderName(buf: []u8, name: []const u8, version: []const u8) error{ InvalidVersion, NoSpaceLeft }![]const u8 {
    const v = Version.parse(version) orelse return error.InvalidVersion;
    return v.folderName(buf, name);
}

fn listMatches(list: []const []const u8, cur: []const u8) bool {
    var has_positive = false;
    var found = false;
    for (list) |entry| {
        if (entry.len > 0 and entry[0] == '!') {
            if (std.mem.eql(u8, entry[1..], cur)) return false;
        } else {
            has_positive = true;
            if (std.mem.eql(u8, entry, cur)) found = true;
        }
    }
    return !has_positive or found;
}

pub fn matchesPlatform(pkg: Package, os: []const u8, cpu: []const u8) bool {
    return listMatches(pkg.os, os) and listMatches(pkg.cpu, cpu);
}

pub fn npmOs(zig_os: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, zig_os, "macos")) return "darwin";
    if (std.mem.eql(u8, zig_os, "linux")) return "linux";
    return null;
}

pub fn npmCpu(zig_arch: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, zig_arch, "aarch64")) return "arm64";
    if (std.mem.eql(u8, zig_arch, "x86_64")) return "x64";
    return null;
}

const wy_p = [5]u64{ 0xa0761d6478bd642f, 0xe7037ed1a0b428db, 0x8ebc6af09c88c6e3, 0x589965cc75374cc3, 0x1d8e4e27c47d124f };

fn mum(a: u64, b: u64) u64 {
    const r = @as(u128, a) * b;
    return @truncate((r >> 64) ^ r);
}

fn mix0(a: u64, b: u64, s: u64) u64 {
    return mum(a ^ s ^ wy_p[0], b ^ s ^ wy_p[1]);
}

fn mix1(a: u64, b: u64, s: u64) u64 {
    return mum(a ^ s ^ wy_p[2], b ^ s ^ wy_p[3]);
}

fn rb(d: []const u8, o: usize, n: usize) u64 {
    var v: u64 = 0;
    var i = n;
    while (i > 0) {
        i -= 1;
        v = (v << 8) | d[o + i];
    }
    return v;
}

fn r8s(d: []const u8, o: usize) u64 {
    return (rb(d, o, 4) << 32) | rb(d, o + 4, 4);
}

fn part(d: []const u8, o: usize, n: usize) u64 {
    return switch (n) {
        1 => rb(d, o, 1),
        2 => rb(d, o, 2),
        3 => (rb(d, o, 2) << 8) | rb(d, o + 2, 1),
        4 => rb(d, o, 4),
        5 => (rb(d, o, 4) << 8) | rb(d, o + 4, 1),
        6 => (rb(d, o, 4) << 16) | rb(d, o + 4, 2),
        7 => (rb(d, o, 4) << 24) | (rb(d, o + 4, 2) << 8) | rb(d, o + 6, 1),
        8 => r8s(d, o),
        else => unreachable,
    };
}

fn fin(s: u64, d: []const u8, o: usize, n: usize, comptime mix: fn (u64, u64, u64) u64) u64 {
    if (n == 0) return s;
    if (n <= 8) return mix(part(d, o, n), wy_p[4], s);
    return mix(r8s(d, o), part(d, o + 8, n - 8), s);
}

pub fn wyhash11(seed: u64, input: []const u8) u64 {
    var s = seed;
    var i: usize = 0;
    while (i + 32 <= input.len) : (i += 32) {
        s = mix0(rb(input, i, 8), rb(input, i + 8, 8), s) ^ mix1(rb(input, i + 16, 8), rb(input, i + 24, 8), s);
    }
    const n = input.len - i;
    if (n <= 16) {
        s = fin(s, input, i, n, mix0);
    } else {
        s = mix0(r8s(input, i), r8s(input, i + 8), s) ^ fin(s, input, i + 16, n - 16, mix1);
    }
    return mum(s ^ input.len, wy_p[4]);
}
