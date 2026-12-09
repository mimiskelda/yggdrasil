const std = @import("std");
const Allocator = std.mem.Allocator;
const lock = @import("lock.zig");
const Provider = lock.Provider;

pub const protocol_version = 3;
const max_urls = 64;

pub const Response = struct {
    url: []const u8,
    status: i64,
    body: []const u8 = "",
};

pub const Entry = struct {
    path: []const u8,
    sha256: []const u8,
    executable: bool = false,
};

const Lockfile = struct {
    path: []const u8,
    contents: []const u8,
};

const Platform = struct {
    os: []const u8,
    arch: []const u8,
};

const Request = struct {
    protocol: i64,
    request: []const u8,
    store: []const u8 = "",
    lockfiles: []const Lockfile,
    platform: Platform,
    round: i64 = 0,
    responses: []const Response = &.{},
    listing: []const Entry = &.{},
};

pub const Archive = struct {
    url: []const u8,
    sha256: []const u8,
    format: []const u8 = "zip",
    strip_components: u32 = 0,
    dest: []const u8,
};

const Discovery = struct {
    @"providers.v1": ?[]const u8 = null,
};

const Download = struct {
    download_url: ?[]const u8 = null,
    shasum: ?[]const u8 = null,
    os: ?[]const u8 = null,
    arch: ?[]const u8 = null,
    filename: ?[]const u8 = null,
};

const Error = error{ InvalidInput, OutOfMemory };

const Context = struct {
    a: Allocator,
    path: []const u8,
    providers: []const Provider,
    platform: []const u8,
    message: *[]const u8,

    fn fail(self: Context, comptime fmt: []const u8, args: anytype) Error {
        self.message.* = try std.fmt.allocPrint(self.a, fmt, args);
        return error.InvalidInput;
    }

    fn dest(self: Context, p: Provider) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(self.a, "{s}/{s}/{s}/{s}/{s}", .{ p.host, p.namespace, p.type, p.version, self.platform });
    }
};

pub fn terraformOs(os: []const u8) ?[]const u8 {
    const names = [_][2][]const u8{
        .{ "macos", "darwin" },
        .{ "linux", "linux" },
        .{ "windows", "windows" },
        .{ "freebsd", "freebsd" },
        .{ "openbsd", "openbsd" },
    };
    for (names) |n| if (std.mem.eql(u8, n[0], os)) return n[1];
    return null;
}

pub fn terraformArch(arch: []const u8) ?[]const u8 {
    const names = [_][2][]const u8{
        .{ "x86_64", "amd64" },
        .{ "aarch64", "arm64" },
        .{ "x86", "386" },
        .{ "arm", "arm" },
    };
    for (names) |n| if (std.mem.eql(u8, n[0], arch)) return n[1];
    return null;
}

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
        else => {
            message.* = try std.fmt.allocPrint(a, "malformed store request: {s}", .{@errorName(err)});
            return error.InvalidInput;
        },
    };
    if (request.protocol != protocol_version) {
        message.* = try std.fmt.allocPrint(a, "unsupported store protocol {d}", .{request.protocol});
        return error.InvalidInput;
    }
    const check = std.mem.eql(u8, request.request, "check");
    if (!check and !std.mem.eql(u8, request.request, "store")) {
        message.* = try std.fmt.allocPrint(a, "unknown store request \"{s}\"", .{request.request});
        return error.InvalidInput;
    }
    const os = terraformOs(request.platform.os) orelse {
        message.* = try std.fmt.allocPrint(a, "unsupported platform: Terraform providers are not built for os \"{s}\"", .{request.platform.os});
        return error.InvalidInput;
    };
    const arch = terraformArch(request.platform.arch) orelse {
        message.* = try std.fmt.allocPrint(a, "unsupported platform: Terraform providers are not built for arch \"{s}\"", .{request.platform.arch});
        return error.InvalidInput;
    };
    const lockfile = try onlyLockfile(a, request.store, request.lockfiles, message);
    const providers = try lock.parse(a, lockfile.path, lockfile.contents, message);
    const cx: Context = .{
        .a = a,
        .path = lockfile.path,
        .providers = providers,
        .platform = try std.fmt.allocPrint(a, "{s}_{s}", .{ os, arch }),
        .message = message,
    };

    if (check) {
        try verify(cx, request.listing);
        return json(a, .{ .protocol = protocol_version, .ok = true });
    }
    if (providers.len == 0) return storeReply(a, &.{}, false);
    return switch (request.round) {
        0 => json(a, .{ .protocol = protocol_version, .fetch = try discoveryUrls(cx) }),
        1 => json(a, .{ .protocol = protocol_version, .fetch = try downloadEndpoints(cx, os, arch, request.responses) }),
        2 => storeReply(a, try archives(cx, os, arch, request.responses), true),
        else => cx.fail("unexpected store round {d}: the providers store takes 3 rounds", .{request.round}),
    };
}

fn onlyLockfile(a: Allocator, name: []const u8, lockfiles: []const Lockfile, message: *[]const u8) Error!Lockfile {
    if (lockfiles.len == 1) return lockfiles[0];
    var paths: std.ArrayList(u8) = .empty;
    for (lockfiles, 0..) |l, i| {
        if (i > 0) try paths.appendSlice(a, ", ");
        try paths.appendSlice(a, l.path);
    }
    message.* = try std.fmt.allocPrint(a, "store \"{s}\" takes exactly one lock file and was given {d}{s}{s}", .{ name, lockfiles.len, if (lockfiles.len == 0) "" else ": ", paths.items });
    return error.InvalidInput;
}

fn hosts(cx: Context) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    outer: for (cx.providers) |p| {
        for (out.items) |h| if (std.mem.eql(u8, h, p.host)) continue :outer;
        try out.append(cx.a, p.host);
    }
    return out.items;
}

fn discoveryUrl(a: Allocator, host: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s}://{s}/.well-known/terraform.json", .{ if (isLoopback(host)) "http" else "https", host });
}

pub fn isLoopback(host: []const u8) bool {
    const name = if (std.mem.findScalar(u8, host, ':')) |i| host[0..i] else host;
    return std.mem.eql(u8, name, "127.0.0.1") or std.ascii.eqlIgnoreCase(name, "localhost");
}

fn discoveryUrls(cx: Context) Error![]const []const u8 {
    const hs = try hosts(cx);
    if (hs.len > max_urls) return cx.fail("{s} names {d} provider hosts; the store fetches at most {d} per round", .{ cx.path, hs.len, max_urls });
    const urls = try cx.a.alloc([]const u8, hs.len);
    for (hs, urls) |h, *u| u.* = try discoveryUrl(cx.a, h);
    return urls;
}

fn expectResponses(cx: Context, what: []const u8, want: usize, responses: []const Response) Error!void {
    if (responses.len != want) return cx.fail("expected {d} {s} responses, got {d}", .{ want, what, responses.len });
}

fn downloadEndpoints(cx: Context, os: []const u8, arch: []const u8, responses: []const Response) Error![]const []const u8 {
    const hs = try hosts(cx);
    try expectResponses(cx, "service discovery", hs.len, responses);
    if (cx.providers.len > max_urls) return cx.fail("{s} locks {d} providers; the store fetches at most {d} per round", .{ cx.path, cx.providers.len, max_urls });
    const bases = try cx.a.alloc([]const u8, hs.len);
    for (hs, responses, bases) |h, r, *base| {
        const url = try discoveryUrl(cx.a, h);
        if (r.status != 200) return cx.fail("host {s}: service discovery {s} returned status {d}", .{ h, url, r.status });
        const doc = std.json.parseFromSliceLeaky(Discovery, cx.a, r.body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return cx.fail("host {s}: service discovery {s} is not a valid discovery document", .{ h, url }),
        };
        base.* = try resolveUrl(cx.a, url, doc.@"providers.v1" orelse return cx.fail("host {s}: service discovery {s} has no providers.v1 service", .{ h, url }));
    }
    const urls = try cx.a.alloc([]const u8, cx.providers.len);
    for (cx.providers, urls) |p, *u| {
        const base = for (hs, bases) |h, b| {
            if (std.mem.eql(u8, h, p.host)) break b;
        } else unreachable;
        const rel = try std.fmt.allocPrint(cx.a, "{s}/{s}/{s}/download/{s}/{s}", .{ p.namespace, p.type, p.version, os, arch });
        u.* = try resolveUrl(cx.a, base, rel);
    }
    return urls;
}

fn archives(cx: Context, os: []const u8, arch: []const u8, responses: []const Response) Error![]const Archive {
    try expectResponses(cx, "provider download", cx.providers.len, responses);
    const out = try cx.a.alloc(Archive, cx.providers.len);
    for (cx.providers, responses, out) |p, r, *archive| {
        if (r.status == 404) return cx.fail("provider {s}/{s}/{s} {s}: the registry has no build for {s} ({s} returned status 404)", .{ p.host, p.namespace, p.type, p.version, cx.platform, r.url });
        if (r.status != 200) return cx.fail("provider {s}/{s}/{s} {s}: {s} returned status {d}", .{ p.host, p.namespace, p.type, p.version, r.url, r.status });
        const d = std.json.parseFromSliceLeaky(Download, cx.a, r.body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return cx.fail("provider {s}/{s}/{s} {s}: {s} is not a valid download response", .{ p.host, p.namespace, p.type, p.version, r.url }),
        };
        const download_url = d.download_url orelse return cx.fail("provider {s}/{s}/{s} {s}: {s} has no download_url", .{ p.host, p.namespace, p.type, p.version, r.url });
        const shasum = d.shasum orelse return cx.fail("provider {s}/{s}/{s} {s}: {s} has no shasum", .{ p.host, p.namespace, p.type, p.version, r.url });
        if ((d.os != null and !std.mem.eql(u8, d.os.?, os)) or (d.arch != null and !std.mem.eql(u8, d.arch.?, arch)))
            return cx.fail("provider {s}/{s}/{s} {s}: {s} describes a {s}_{s} package, not {s}", .{ p.host, p.namespace, p.type, p.version, r.url, d.os orelse os, d.arch orelse arch, cx.platform });
        const sha = try std.ascii.allocLowerString(cx.a, shasum);
        if (!lock.isHex64(sha)) return cx.fail("provider {s}/{s}/{s} {s}: {s} has an invalid shasum \"{s}\"", .{ p.host, p.namespace, p.type, p.version, r.url, shasum });
        const known = for (p.zh) |z| {
            if (std.mem.eql(u8, z, sha)) break true;
        } else false;
        if (!known) return cx.fail("provider {s}/{s}/{s} {s}: {s} has no zh: hash for {s}; run `tofu providers lock -platform={s}` (add every platform you build on) and commit the lock", .{ p.host, p.namespace, p.type, p.version, cx.path, cx.platform, cx.platform });
        archive.* = .{ .url = try resolveUrl(cx.a, r.url, download_url), .sha256 = sha, .dest = try cx.dest(p) };
    }
    return out;
}

fn verify(cx: Context, listing: []const Entry) Error!void {
    for (cx.providers) |p| {
        const dest = try cx.dest(p);
        var files: std.ArrayList(Entry) = .empty;
        for (listing) |e| {
            if (e.path.len > dest.len and std.mem.startsWith(u8, e.path, dest) and e.path[dest.len] == '/') {
                const sha = try std.ascii.allocLowerString(cx.a, e.sha256);
                if (!lock.isHex64(sha)) return cx.fail("store listing: invalid sha256 \"{s}\" for {s}", .{ e.sha256, e.path });
                try files.append(cx.a, .{ .path = e.path[dest.len + 1 ..], .sha256 = sha });
            }
        }
        if (files.items.len == 0) return cx.fail("provider {s}/{s}/{s} {s}: the store has no files under {s}", .{ p.host, p.namespace, p.type, p.version, dest });
        const h1 = try hash1(cx.a, files.items);
        const known = for (p.h1) |h| {
            if (std.mem.eql(u8, h, h1)) break true;
        } else false;
        if (!known) return cx.fail("provider {s}/{s}/{s} {s}: {s} has no h1: hash matching the {s} package; run `tofu providers lock -platform={s}` (add every platform you build on) and commit the lock", .{ p.host, p.namespace, p.type, p.version, cx.path, cx.platform, cx.platform });
    }
}

pub fn hash1(a: Allocator, files: []Entry) Allocator.Error![]const u8 {
    std.mem.sort(Entry, files, {}, struct {
        fn lt(_: void, x: Entry, y: Entry) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.lt);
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

pub fn resolveUrl(a: Allocator, base: []const u8, ref: []const u8) Allocator.Error![]const u8 {
    if (hasScheme(ref)) return ref;
    const scheme_end = (std.mem.indexOfScalar(u8, base, ':') orelse return ref) + 1;
    const scheme = base[0..scheme_end];
    if (std.mem.startsWith(u8, ref, "//")) return std.mem.concat(a, u8, &.{ scheme, ref });
    var rest = base[scheme_end..];
    if (std.mem.indexOfAny(u8, rest, "?#")) |i| rest = rest[0..i];
    var authority: []const u8 = "";
    if (std.mem.startsWith(u8, rest, "//")) {
        const end = std.mem.indexOfScalarPos(u8, rest, 2, '/') orelse rest.len;
        authority = rest[0..end];
        rest = rest[end..];
    }
    if (ref.len == 0) return std.mem.concat(a, u8, &.{ scheme, authority, rest });
    const split = std.mem.indexOfAny(u8, ref, "?#") orelse ref.len;
    const ref_path = ref[0..split];
    const suffix = ref[split..];
    if (ref_path.len == 0) return std.mem.concat(a, u8, &.{ scheme, authority, rest, suffix });
    const merged = if (ref_path[0] == '/')
        ref_path
    else if (rest.len == 0)
        try std.mem.concat(a, u8, &.{ "/", ref_path })
    else
        try std.mem.concat(a, u8, &.{ rest[0 .. std.mem.lastIndexOfScalar(u8, rest, '/').? + 1], ref_path });
    return std.mem.concat(a, u8, &.{ scheme, authority, try removeDots(a, merged), suffix });
}

fn hasScheme(s: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return false;
    if (colon == 0 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[0..colon]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return false;
    }
    return true;
}

fn removeDots(a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, path[1..], '/');
    while (it.next()) |seg| {
        const last = it.peek() == null;
        if (std.mem.eql(u8, seg, ".")) {
            if (last) try out.append(a, "");
        } else if (std.mem.eql(u8, seg, "..")) {
            _ = out.pop();
            if (last) try out.append(a, "");
        } else try out.append(a, seg);
    }
    const joined = try std.mem.join(a, "/", out.items);
    return std.mem.concat(a, u8, &.{ "/", joined });
}

fn storeReply(a: Allocator, list: []const Archive, check: bool) Allocator.Error![]const u8 {
    const no_files: []const []const u8 = &.{};
    return json(a, .{ .protocol = protocol_version, .store = .{ .archives = list, .files = no_files, .check = check } });
}

fn json(a: Allocator, value: anytype) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var jws: std.json.Stringify = .{ .writer = &out.writer };
    jws.write(value) catch return error.OutOfMemory;
    return out.written();
}

pub fn failure(a: Allocator, message: []const u8) Allocator.Error![]const u8 {
    return json(a, .{ .protocol = protocol_version, .@"error" = message });
}
