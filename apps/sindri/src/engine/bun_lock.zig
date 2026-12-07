const std = @import("std");
const Allocator = std.mem.Allocator;
const diagnostic = @import("diagnostic.zig");

const Diagnostic = diagnostic.Diagnostic;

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
    integrity: [64]u8,
    os: []const []const u8,
    cpu: []const []const u8,
    cache_folder: []const u8,
};

pub const Lockfile = struct {
    arena: std.heap.ArenaAllocator,
    packages: []const Package,

    pub fn deinit(self: *Lockfile) void {
        self.arena.deinit();
    }
};

pub fn parse(gpa: Allocator, bytes: []const u8, registry: []const u8, diag: ?*Diagnostic) ParseError!Lockfile {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const s = scratch.allocator();

    const root = try parseDocument(s, bytes, diag);
    const packages = root.get("packages") orelse
        return fail(diag, error.InvalidLockfile, "missing \"packages\"", .{});
    if (packages != .object) return fail(diag, error.InvalidLockfile, "\"packages\" is not an object", .{});

    const reg = std.mem.trimEnd(u8, registry, "/");
    var list: std.ArrayList(Package) = .empty;
    var by_id: std.StringHashMapUnmanaged(usize) = .empty;

    var it = packages.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const pkg = try parseEntry(s, key, entry.value_ptr.*, reg, diag) orelse continue;
        const id = entry.value_ptr.array.items[0].string;
        const gop = try by_id.getOrPut(s, id);
        if (gop.found_existing) {
            if (!std.mem.eql(u8, &list.items[gop.value_ptr.*].integrity, &pkg.integrity))
                return fail(diag, error.InvalidLockfile, "package \"{s}\": conflicting integrity for \"{s}\"", .{ key, id });
            continue;
        }
        gop.value_ptr.* = list.items.len;
        try list.append(s, pkg);
    }

    std.mem.sort(Package, list.items, {}, struct {
        fn lessThan(_: void, lhs: Package, rhs: Package) bool {
            return std.mem.order(u8, lhs.cache_folder, rhs.cache_folder) == .lt;
        }
    }.lessThan);

    const a = arena.allocator();
    const owned = try a.alloc(Package, list.items.len);
    for (owned, list.items) |*o, p| o.* = .{
        .name = try a.dupe(u8, p.name),
        .version = try a.dupe(u8, p.version),
        .url = try a.dupe(u8, p.url),
        .integrity = p.integrity,
        .os = try dupeStrings(a, p.os),
        .cpu = try dupeStrings(a, p.cpu),
        .cache_folder = try a.dupe(u8, p.cache_folder),
    };
    return .{ .arena = arena, .packages = owned };
}

fn dupeStrings(a: Allocator, strings: []const []const u8) Allocator.Error![]const []const u8 {
    if (strings.len == 0) return &.{};
    const out = try a.alloc([]const u8, strings.len);
    for (out, strings) |*o, str| o.* = try a.dupe(u8, str);
    return out;
}

pub fn parseDocument(a: Allocator, bytes: []const u8, diag: ?*Diagnostic) ParseError!std.json.ObjectMap {
    const json = try stripTrailingCommas(a, bytes);
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(diag, error.InvalidLockfile, "not valid JSON ({s})", .{@errorName(err)}),
    };
    if (root != .object) return fail(diag, error.InvalidLockfile, "top level is not an object", .{});

    const version = root.object.get("lockfileVersion") orelse
        return fail(diag, error.InvalidLockfile, "missing \"lockfileVersion\"", .{});
    if (version != .integer) return fail(diag, error.InvalidLockfile, "\"lockfileVersion\" is not an integer", .{});
    if (version.integer != 1 and version.integer != 2)
        return fail(diag, error.UnsupportedLockfileVersion, "unsupported lockfileVersion {d} (expected 1 or 2)", .{version.integer});
    return root.object;
}

fn parseEntry(a: Allocator, key: []const u8, value: std.json.Value, registry: []const u8, diag: ?*Diagnostic) ParseError!?Package {
    if (value != .array or value.array.items.len == 0 or value.array.items[0] != .string)
        return fail(diag, error.InvalidLockfile, "package \"{s}\": expected an array starting with \"<name>@<version>\"", .{key});
    const items = value.array.items;
    const id = items[0].string;

    const at = if (id.len > 1) std.mem.findScalarLast(u8, id[1..], '@') else null;
    if (at == null) return fail(diag, error.InvalidLockfile, "package \"{s}\": id \"{s}\" has no \"@<version>\"", .{ key, id });
    const name = id[0 .. at.? + 1];
    const resolution = id[at.? + 2 ..];

    for ([_][]const u8{ "workspace:", "link:", "file:", "root:" }) |p| {
        if (std.mem.startsWith(u8, resolution, p)) return null;
    }
    const remote = [_][]const u8{ "github:", "git+", "git:", "http:", "https:" };
    for (remote) |p| {
        if (std.mem.startsWith(u8, resolution, p))
            return fail(diag, error.UnsupportedDependency, "package \"{s}\": git and tarball-URL dependencies are not supported", .{key});
    }
    if (std.mem.find(u8, resolution, "://") != null)
        return fail(diag, error.UnsupportedDependency, "package \"{s}\": git and tarball-URL dependencies are not supported", .{key});

    if (!validName(name)) return fail(diag, error.InvalidLockfile, "package \"{s}\": invalid package name \"{s}\"", .{ key, name });
    const ver = Version.parse(resolution) orelse
        return fail(diag, error.InvalidLockfile, "package \"{s}\": invalid version \"{s}\"", .{ key, resolution });

    if (items.len != 4 or items[1] != .string or items[2] != .object or items[3] != .string)
        return fail(diag, error.InvalidLockfile, "package \"{s}\": expected [id, url, meta, integrity]", .{key});

    const url = if (items[1].string.len == 0) blk: {
        const base = if (std.mem.findScalar(u8, name, '/')) |slash| name[slash + 1 ..] else name;
        break :blk try std.fmt.allocPrint(a, "{s}/{s}/-/{s}-{s}.tgz", .{ registry, name, base, resolution });
    } else items[1].string;

    const integrity = decodeIntegrity(items[3].string) orelse
        return fail(diag, error.InvalidLockfile, "package \"{s}\": integrity must be \"sha512-<base64 of 64 bytes>\"", .{key});

    const meta = items[2].object;
    const os = try platformList(a, meta.get("os")) orelse
        return fail(diag, error.InvalidLockfile, "package \"{s}\": \"os\" must be a string or an array of strings", .{key});
    const cpu = try platformList(a, meta.get("cpu")) orelse
        return fail(diag, error.InvalidLockfile, "package \"{s}\": \"cpu\" must be a string or an array of strings", .{key});

    var folder_buf: [512]u8 = undefined;
    const folder = ver.folderName(&folder_buf, name) catch
        return fail(diag, error.InvalidLockfile, "package \"{s}\": name too long", .{key});

    return .{
        .name = name,
        .version = resolution,
        .url = url,
        .integrity = integrity,
        .os = os,
        .cpu = cpu,
        .cache_folder = try a.dupe(u8, folder),
    };
}

fn fail(diag: ?*Diagnostic, err: ParseError, comptime fmt: []const u8, args: anytype) ParseError {
    diagnostic.report(diag, fmt, args);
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

fn stripTrailingCommas(a: Allocator, bytes: []const u8) Allocator.Error![]u8 {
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

const testing = std.testing;

const hello_sri = "sha512-m3HSJL1i83hdltRq0+o9czGb+8KJDKra4t/3JRlnPKcjI8PZm6XBHXx6zG4UuMXaDEZjR1wuXDre9G9zvN7AQw==";
const world_sri = "sha512-EYU99A9LK5GdOBX2R5LljQhmN2eklLy7OMCyOJ2RQLuxcCgbSoR753V73hLJzQBUzjZS0K06GgySurtpeYJG7g==";

fn expectParseError(expected: ParseError, bytes: []const u8, needle: []const u8) !void {
    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(expected, parse(testing.allocator, bytes, "https://registry.npmjs.org", &diag));
    const msg = diag.get() orelse return error.TestExpectedMessage;
    if (std.mem.find(u8, msg, needle) == null) {
        std.debug.print("message \"{s}\" lacks \"{s}\"\n", .{ msg, needle });
        return error.TestUnexpectedMessage;
    }
}

fn entryLockfile(comptime entry: []const u8) []const u8 {
    return "{ \"lockfileVersion\": 1, \"packages\": { \"x\": " ++ entry ++ " } }";
}

test "parse reads npm packages with resolved urls, integrity and platform meta, sorted and deduplicated" {
    const lock =
        \\{
        \\  "lockfileVersion": 1,
        \\  "workspaces": {
        \\    "": { "name": "root", "dependencies": { "citty": "^0.2.2", }, },
        \\  },
        \\  "packages": {
        \\    "typescript": ["typescript@5.9.3", "", { "bin": { "tsc": "bin/tsc" } }, "
    ++ hello_sri ++
        \\"],
        \\    "citty": ["citty@0.2.2", "", {}, "
    ++ world_sri ++
        \\",],
        \\    "@octokit/plugin-paginate-rest": ["@octokit/plugin-paginate-rest@11.4.4-cjs.2", "", { "peerDependencies": { "@octokit/core": ">=6" } }, "
    ++ hello_sri ++
        \\"],
        \\    "my-lib": ["my-lib@workspace:libs/ts/my-lib"],
        \\    "a/typescript": ["typescript@5.9.3", "", {}, "
    ++ hello_sri ++
        \\"],
        \\    "@esbuild/darwin-arm64": ["@esbuild/darwin-arm64@0.25.0", "", { "os": "darwin", "cpu": ["arm64"], }, "
    ++ world_sri ++
        \\"],
        \\    "mirror": ["mirror@1.0.0+build.7", "https://mirror.example/mirror-1.0.0.tgz", {}, "
    ++ world_sri ++
        \\"],
        \\  },
        \\}
    ;
    var lf = try parse(testing.allocator, lock, "https://registry.npmjs.org/", null);
    defer lf.deinit();

    const want = [_]struct { folder: []const u8, url: []const u8 }{
        .{ .folder = "@esbuild/darwin-arm64@0.25.0@@@1", .url = "https://registry.npmjs.org/@esbuild/darwin-arm64/-/darwin-arm64-0.25.0.tgz" },
        .{ .folder = "@octokit/plugin-paginate-rest@11.4.4-0e40aeb971250b85@@@1", .url = "https://registry.npmjs.org/@octokit/plugin-paginate-rest/-/plugin-paginate-rest-11.4.4-cjs.2.tgz" },
        .{ .folder = "citty@0.2.2@@@1", .url = "https://registry.npmjs.org/citty/-/citty-0.2.2.tgz" },
        .{ .folder = "mirror@1.0.0+BAA767C3E245FB17@@@1", .url = "https://mirror.example/mirror-1.0.0.tgz" },
        .{ .folder = "typescript@5.9.3@@@1", .url = "https://registry.npmjs.org/typescript/-/typescript-5.9.3.tgz" },
    };
    try testing.expectEqual(want.len, lf.packages.len);
    for (want, lf.packages) |w, p| {
        try testing.expectEqualStrings(w.folder, p.cache_folder);
        try testing.expectEqualStrings(w.url, p.url);
    }

    const esbuild = lf.packages[0];
    try testing.expectEqualStrings("@esbuild/darwin-arm64", esbuild.name);
    try testing.expectEqual(1, esbuild.os.len);
    try testing.expectEqualStrings("darwin", esbuild.os[0]);
    try testing.expectEqualStrings("arm64", esbuild.cpu[0]);
    try testing.expect(matchesPlatform(esbuild, "darwin", "arm64"));
    try testing.expect(!matchesPlatform(esbuild, "linux", "arm64"));

    const octokit = lf.packages[1];
    try testing.expectEqualStrings("11.4.4-cjs.2", octokit.version);
    try testing.expectEqualSlices(u8, &.{ 0x9b, 0x71, 0xd2, 0x24, 0xbd, 0x62 }, octokit.integrity[0..6]);
    try testing.expectEqual(0, octokit.os.len);

    try testing.expectEqualStrings("1.0.0+build.7", lf.packages[3].version);
}

test "parse accepts a lockfile without npm packages" {
    var lf = try parse(testing.allocator,
        \\{ "lockfileVersion": 2, "packages": { "app": ["app@workspace:apps/app"], "l": ["l@link:../l"], }, }
    , "https://registry.npmjs.org", null);
    defer lf.deinit();
    try testing.expectEqual(0, lf.packages.len);
}

test "parse rejects malformed lockfiles with a message" {
    try expectParseError(error.InvalidLockfile, "{ \"lockfileVersion\": 1, ", "not valid JSON");
    try expectParseError(error.InvalidLockfile, "{ \"lockfileVersion\": 1 }", "missing \"packages\"");
    try expectParseError(error.UnsupportedLockfileVersion, "{ \"lockfileVersion\": 3, \"packages\": {} }", "lockfileVersion 3");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@1.0.0\", \"\", {}]"), "package \"x\": expected [id, url, meta, integrity]");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@1.0.0\", \"\", {}, \"sha1-qZk+NkcGgWq6PiVxeFDCbJzQ2J0=\"]"), "package \"x\": integrity");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@1.0.0\", \"\", {}, \"sha512-!!!!\"]"), "package \"x\": integrity");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@1.0.0\", \"\", {}, \"sha512-qZk+NkcGgWq6PiVxeFDCbJzQ2J0=\"]"), "package \"x\": integrity");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@1.0\", \"\", {}, \"" ++ hello_sri ++ "\"]"), "invalid version \"1.0\"");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@^1.0.0\", \"\", {}, \"" ++ hello_sri ++ "\"]"), "invalid version");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@1.0.0-\", \"\", {}, \"" ++ hello_sri ++ "\"]"), "invalid version");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"../x@1.0.0\", \"\", {}, \"" ++ hello_sri ++ "\"]"), "invalid package name");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@1.0.0\", \"\", { \"os\": 1 }, \"" ++ hello_sri ++ "\"]"), "\"os\"");
    try expectParseError(error.UnsupportedDependency, entryLockfile("[\"x@github:o/x#abc\", {}, \"o-x-abc\"]"), "package \"x\": git and tarball-URL");
    try expectParseError(error.UnsupportedDependency, entryLockfile("[\"x@git+https://h/x.git#abc\", {}, \"abc\"]"), "not supported");
    try expectParseError(error.UnsupportedDependency, entryLockfile("[\"x@https://h/x.tgz\", {}]"), "not supported");
    try expectParseError(error.InvalidLockfile,
        \\{ "lockfileVersion": 1, "packages": {
        \\  "x": ["x@1.0.0", "", {}, "
    ++ hello_sri ++
        \\"],
        \\  "y/x": ["x@1.0.0", "", {}, "
    ++ world_sri ++
        \\"] } }
    , "conflicting integrity for \"x@1.0.0\"");
}

test "trailing-comma stripping leaves commas inside strings alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try stripTrailingCommas(arena.allocator(), "{\"a\": \"x,}\", \"b\": [\"\\\",]\", 1, ], }");
    try testing.expectEqualStrings("{\"a\": \"x,}\", \"b\": [\"\\\",]\", 1 ] }", out);
}

test "matchesPlatform follows npm os/cpu rules" {
    const P = struct {
        fn pkg(os: []const []const u8, cpu: []const []const u8) Package {
            return .{ .name = "p", .version = "1.0.0", .url = "", .integrity = @splat(0), .os = os, .cpu = cpu, .cache_folder = "" };
        }
    };
    try testing.expect(matchesPlatform(P.pkg(&.{}, &.{}), "linux", "x64"));
    try testing.expect(matchesPlatform(P.pkg(&.{ "darwin", "linux" }, &.{"x64"}), "linux", "x64"));
    try testing.expect(!matchesPlatform(P.pkg(&.{"darwin"}, &.{}), "linux", "x64"));
    try testing.expect(!matchesPlatform(P.pkg(&.{}, &.{"arm64"}), "linux", "x64"));
    try testing.expect(!matchesPlatform(P.pkg(&.{"!linux"}, &.{}), "linux", "x64"));
    try testing.expect(matchesPlatform(P.pkg(&.{"!win32"}, &.{}), "linux", "x64"));
    try testing.expect(!matchesPlatform(P.pkg(&.{ "!win32", "darwin" }, &.{}), "linux", "x64"));
    try testing.expect(!matchesPlatform(P.pkg(&.{"none"}, &.{}), "linux", "x64"));
    try testing.expect(!matchesPlatform(P.pkg(&.{}, &.{"none"}), "darwin", "arm64"));
}

test "npmOs and npmCpu map Zig names onto npm names" {
    try testing.expectEqualStrings("darwin", npmOs("macos").?);
    try testing.expectEqualStrings("linux", npmOs("linux").?);
    try testing.expect(npmOs("windows") == null);
    try testing.expectEqualStrings("arm64", npmCpu("aarch64").?);
    try testing.expectEqualStrings("x64", npmCpu("x86_64").?);
    try testing.expect(npmCpu("riscv64") == null);
}

test "cacheFolderName matches Bun's install cache" {
    var buf: [256]u8 = undefined;
    const cases = [_][3][]const u8{
        .{ "@octokit/plugin-paginate-rest", "11.4.4-cjs.2", "@octokit/plugin-paginate-rest@11.4.4-0e40aeb971250b85@@@1" },
        .{ "@octokit/plugin-rest-endpoint-methods", "13.3.2-cjs.1", "@octokit/plugin-rest-endpoint-methods@13.3.2-ec7b5e1ef906f68d@@@1" },
        .{ "youch", "4.1.0-beta.10", "youch@4.1.0-34e818d16cdc73f9@@@1" },
        .{ "citty", "0.2.2", "citty@0.2.2@@@1" },
        .{ "b", "1.2.3-cjs.2+cjs.1", "b@1.2.3-0e40aeb971250b85+EC7B5E1EF906F68D@@@1" },
    };
    for (cases) |c| try testing.expectEqualStrings(c[2], try cacheFolderName(&buf, c[0], c[1]));
    try testing.expectError(error.InvalidVersion, cacheFolderName(&buf, "x", "1.2"));
    try testing.expectError(error.NoSpaceLeft, cacheFolderName(buf[0..8], "citty", "0.2.2"));
}

test "wyhash11 matches Bun's legacy wyhash on every tail length" {
    const cases = [_]struct { []const u8, u64 }{
        .{ "", 0x0000000000000000 },
        .{ "a", 0x69f6286685d0d6e0 },
        .{ "ab", 0x83074df148a8c19d },
        .{ "abc", 0xc5f18ba91f94800d },
        .{ "abcd", 0xbd57b69d939e1f3b },
        .{ "abcde", 0xd2cdff7bd1325d90 },
        .{ "abcdef", 0x68915510e506e794 },
        .{ "abcdefg", 0xe0dba9141ef76174 },
        .{ "abcdefgh", 0x1e231959078545d1 },
        .{ "abcdefghi", 0x1d7ef2ffcbb16f04 },
        .{ "abcdefghijklmnop", 0x5d9bbb82f5d6c2ce },
        .{ "abcdefghijklmnopq", 0x5922607915c550e7 },
        .{ "abcdefghijklmnopqrstuvwxyz01234", 0xc8c07a13e08fc523 },
        .{ "abcdefghijklmnopqrstuvwxyz012345", 0xdecb2e4157851366 },
        .{ "abcdefghijklmnopqrstuvwxyz0123456", 0xbd47d2fe8cbdaa37 },
        .{ "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ+/abcdefghij", 0xb2c49ceedd5f8c6c },
        .{ "cjs.2", 0x0e40aeb971250b85 },
        .{ "cjs.1", 0xec7b5e1ef906f68d },
        .{ "beta.10", 0x34e818d16cdc73f9 },
    };
    for (cases) |c| try testing.expectEqual(c[1], wyhash11(0, c[0]));
}

test "parse rejects versions with leading zeros, which would share another version's cache folder" {
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@1.02.0\", \"\", {}, \"" ++ hello_sri ++ "\"]"), "invalid version \"1.02.0\"");
    try expectParseError(error.InvalidLockfile, entryLockfile("[\"x@01.2.0\", \"\", {}, \"" ++ hello_sri ++ "\"]"), "invalid version");
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("x@0.10.0@@@1", try cacheFolderName(&buf, "x", "0.10.0"));
    try testing.expectError(error.InvalidVersion, cacheFolderName(&buf, "x", "0.010.0"));
}

test "parse rejects a lockfile with comments instead of misreading it" {
    try expectParseError(error.InvalidLockfile,
        \\{ "lockfileVersion": 1, // "a, }
        \\  "packages": {}, }
    , "not valid JSON");
    try expectParseError(error.InvalidLockfile, "{ \"lockfileVersion\": 1, /* , ] */ \"packages\": {} }", "not valid JSON");
}
