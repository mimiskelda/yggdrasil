const std = @import("std");
const Allocator = std.mem.Allocator;
const digest_mod = @import("../cas/digest.zig");
const validate = @import("../loader/validate.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");

const Diagnostic = diagnostic.Diagnostic;
const Digest = digest_mod.Digest;

pub const protocol_version = 3;
pub const marker_name = ".extracted";
pub const max_fetch_rounds = 4;
pub const max_urls_per_round = 64;
pub const max_body_bytes = 1024 * 1024;
pub const max_archives = 100_000;
pub const max_files = 100_000;
pub const max_file_bytes_total = 16 * 1024 * 1024;
pub const max_strip_components = 16;

pub const StoreError = error{
    PluginProtocol,
    PluginFailed,
    PluginTrapped,
    PluginModuleUnsupported,
    LockfileNotUtf8,
    TooManyFetchRounds,
    TooManyUrls,
    UnsafeStorePath,
    StorePathConflict,
    StoreTooLarge,
    HashNotInLockfile,
    ResponseNotUtf8,
    StoreCheckFailed,
};

pub const Lockfile = struct {
    path: []const u8,
    sha256: [32]u8,
};

pub const Who = struct {
    store: []const u8,
    plugin: []const u8,

    pub fn report(w: Who, diag: ?*Diagnostic, comptime fmt: []const u8, args: anytype) void {
        const d = diag orelse return;
        const msg = std.fmt.allocPrint(d.allocator, fmt, args) catch return;
        defer d.allocator.free(msg);
        d.set("store \"{s}\" (plugin \"{s}\"): {s}", .{ w.store, w.plugin, msg });
    }

    pub fn broke(w: Who, diag: ?*Diagnostic, comptime fmt: []const u8, args: anytype) error{PluginProtocol} {
        w.report(diag, std.fmt.comptimePrint("broke store protocol {d}: ", .{protocol_version}) ++ fmt, args);
        return error.PluginProtocol;
    }
};

pub const Format = enum {
    zip,
    tar,
    tar_gz,
    tar_xz,
    tar_zst,
    file,
};

pub const Pin = union(enum) {
    sha256: [32]u8,
    sha512: [64]u8,
};

pub const Archive = struct {
    url: []const u8,
    sha256: ?[]const u8 = null,
    integrity: ?[]const u8 = null,
    checked: ?[]const u8 = null,
    format: Format,
    strip_components: u32 = 0,
    dest: []const u8,
    normalize: bool = false,

    fn pinCount(ar: Archive) usize {
        return @as(usize, @intFromBool(ar.sha256 != null)) + @intFromBool(ar.integrity != null) + @intFromBool(ar.checked != null);
    }

    pub fn pinName(ar: Archive) []const u8 {
        return if (ar.sha256 != null) "sha256" else if (ar.integrity != null) "integrity" else "checked";
    }

    pub fn pinText(ar: Archive) []const u8 {
        return ar.sha256 orelse ar.integrity orelse ar.checked orelse "";
    }

    pub fn pin(ar: Archive) ?Pin {
        if (ar.pinCount() != 1) return null;
        if (ar.sha256) |hex| {
            if (!validate.isLowerHexSha256(hex)) return null;
            return .{ .sha256 = Digest.parseHexHash(hex) catch return null };
        }
        return .{ .sha512 = parseIntegrity(ar.integrity orelse return null) orelse return null };
    }
};

pub const File = struct {
    path: []const u8,
    contents: []const u8,
    executable: bool = false,
};

pub const Plan = struct {
    archives: []const Archive = &.{},
    files: []const File = &.{},
    check: bool = false,
    read_only: bool = true,
};

pub const Reply = union(enum) {
    fetch: []const []const u8,
    store: Plan,
    ok: []const []const u8,
    failed: []const u8,
};

pub const Response = struct {
    url: []const u8,
    status: u16,
    body: []const u8,
};

pub const ListingEntry = struct {
    path: []const u8,
    sha256: []const u8,
    executable: bool,
};

pub const LockfileText = struct { path: []const u8, contents: []const u8 };
const PlatformJson = struct { os: []const u8, arch: []const u8 };

pub const Request = struct {
    store: []const u8,
    lockfiles: []const LockfileText,
    os: []const u8,
    arch: []const u8,

    pub fn storeJson(r: Request, a: Allocator, round: u32, responses: []const Response) Allocator.Error![]u8 {
        return std.json.Stringify.valueAlloc(a, .{
            .protocol = protocol_version,
            .request = "store",
            .store = r.store,
            .lockfiles = r.lockfiles,
            .platform = PlatformJson{ .os = r.os, .arch = r.arch },
            .round = round,
            .responses = responses,
        }, .{});
    }

    pub fn checkJson(r: Request, a: Allocator, round: u32, listing: []const ListingEntry) Allocator.Error![]u8 {
        return std.json.Stringify.valueAlloc(a, .{
            .protocol = protocol_version,
            .request = "check",
            .store = r.store,
            .lockfiles = r.lockfiles,
            .platform = PlatformJson{ .os = r.os, .arch = r.arch },
            .round = round,
            .listing = listing,
        }, .{});
    }
};

pub fn parseReply(a: Allocator, who: Who, json: []const u8, diag: ?*Diagnostic) (StoreError || Allocator.Error)!Reply {
    const value = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return who.broke(diag, "the reply is not JSON", .{}),
    };
    if (value != .object) return who.broke(diag, "the reply is not a JSON object", .{});
    const obj = value.object;
    const version = obj.get("protocol") orelse return who.broke(diag, "the reply has no \"protocol\"", .{});
    if (version != .integer or version.integer != protocol_version) return who.broke(diag, "the reply's protocol is not {d}", .{protocol_version});
    var kinds: usize = 0;
    for ([_][]const u8{ "error", "fetch", "store", "ok" }) |k| {
        if (obj.contains(k)) kinds += 1;
    }
    if (kinds > 1) return who.broke(diag, "the reply has more than one of \"fetch\", \"store\", \"ok\" and \"error\"", .{});
    if (obj.get("error")) |e| {
        if (e != .string) return who.broke(diag, "\"error\" is not a string", .{});
        return .{ .failed = e.string };
    }
    if (obj.get("fetch")) |f| {
        if (f != .array) return who.broke(diag, "\"fetch\" is not an array", .{});
        const urls = try a.alloc([]const u8, f.array.items.len);
        for (f.array.items, urls) |u, *out| {
            if (u != .string) return who.broke(diag, "a \"fetch\" entry is not a string", .{});
            out.* = u.string;
        }
        return .{ .fetch = urls };
    }
    if (obj.get("store")) |s| {
        if (s != .object) return who.broke(diag, "\"store\" is not an object", .{});
        return .{ .store = try parsePlan(a, who, s.object, diag) };
    }
    if (obj.get("ok")) |ok| {
        if (ok != .bool or !ok.bool) return who.broke(diag, "\"ok\" is not true", .{});
        const verified_v = try optionalArray(who, obj, "verified", diag);
        const verified = try a.alloc([]const u8, verified_v.len);
        for (verified_v, verified) |v, *out| {
            if (v != .string) return who.broke(diag, "a \"verified\" entry is not a string", .{});
            out.* = v.string;
        }
        return .{ .ok = verified };
    }
    return who.broke(diag, "the reply has none of \"fetch\", \"store\", \"ok\" or \"error\"", .{});
}

fn parsePlan(a: Allocator, who: Who, obj: std.json.ObjectMap, diag: ?*Diagnostic) (StoreError || Allocator.Error)!Plan {
    const archives_v = try optionalArray(who, obj, "archives", diag);
    const files_v = try optionalArray(who, obj, "files", diag);
    if (archives_v.len > max_archives) {
        who.report(diag, "the store lists {d} archives; at most {d} are allowed", .{ archives_v.len, max_archives });
        return error.StoreTooLarge;
    }
    if (files_v.len > max_files) {
        who.report(diag, "the store lists {d} files; at most {d} are allowed", .{ files_v.len, max_files });
        return error.StoreTooLarge;
    }
    const archives = try a.alloc(Archive, archives_v.len);
    for (archives_v, archives) |v, *out| {
        if (v != .object) return who.broke(diag, "an \"archives\" entry is not an object", .{});
        const o = v.object;
        const format_name = try requiredString(who, o, "an archive", "format", diag);
        const strip = o.get("strip_components") orelse std.json.Value{ .integer = 0 };
        if (strip != .integer or strip.integer < 0 or strip.integer > max_strip_components)
            return who.broke(diag, "an archive's \"strip_components\" is not an integer from 0 to {d}", .{max_strip_components});
        const sha256 = try optionalString(who, o, "an archive", "sha256", diag);
        const integrity = try optionalString(who, o, "an archive", "integrity", diag);
        const checked = try optionalString(who, o, "an archive", "checked", diag);
        const pins = @as(usize, @intFromBool(sha256 != null)) + @intFromBool(integrity != null) + @intFromBool(checked != null);
        if (pins != 1)
            return who.broke(diag, "an archive has {s} of \"sha256\", \"integrity\" and \"checked\"; it needs exactly one", .{if (pins == 0) "none" else "more than one"});
        if (integrity) |sri| if (parseIntegrity(sri) == null)
            return who.broke(diag, "archive integrity \"{s}\" is not \"sha512-\" and the base64 of 64 bytes", .{sri});
        if (checked) |c| if (c.len == 0)
            return who.broke(diag, "an archive's \"checked\" is empty", .{});
        out.* = .{
            .url = try requiredString(who, o, "an archive", "url", diag),
            .sha256 = sha256,
            .integrity = integrity,
            .checked = checked,
            .format = std.meta.stringToEnum(Format, format_name) orelse
                return who.broke(diag, "archive format \"{s}\" is not zip, tar, tar_gz, tar_xz, tar_zst or file", .{format_name}),
            .strip_components = @intCast(strip.integer),
            .dest = try requiredString(who, o, "an archive", "dest", diag),
            .normalize = try optionalBool(who, o, "an archive's", "normalize", false, diag),
        };
    }
    const files = try a.alloc(File, files_v.len);
    for (files_v, files) |v, *out| {
        if (v != .object) return who.broke(diag, "a \"files\" entry is not an object", .{});
        const o = v.object;
        out.* = .{
            .path = try requiredString(who, o, "a file", "path", diag),
            .contents = try requiredString(who, o, "a file", "contents", diag),
            .executable = try optionalBool(who, o, "a file's", "executable", false, diag),
        };
    }
    return .{
        .archives = archives,
        .files = files,
        .check = try optionalBool(who, obj, "the store's", "check", false, diag),
        .read_only = try optionalBool(who, obj, "the store's", "read_only", true, diag),
    };
}

fn optionalBool(who: Who, obj: std.json.ObjectMap, whose: []const u8, key: []const u8, default: bool, diag: ?*Diagnostic) StoreError!bool {
    const v = obj.get(key) orelse return default;
    if (v != .bool) return who.broke(diag, "{s} \"{s}\" is not a boolean", .{ whose, key });
    return v.bool;
}

fn optionalString(who: Who, obj: std.json.ObjectMap, what: []const u8, key: []const u8, diag: ?*Diagnostic) StoreError!?[]const u8 {
    const v = obj.get(key) orelse return null;
    if (v != .string) return who.broke(diag, "{s}'s \"{s}\" is not a string", .{ what, key });
    return v.string;
}

fn optionalArray(who: Who, obj: std.json.ObjectMap, key: []const u8, diag: ?*Diagnostic) StoreError![]const std.json.Value {
    const v = obj.get(key) orelse return &.{};
    if (v != .array) return who.broke(diag, "\"{s}\" is not an array", .{key});
    return v.array.items;
}

fn requiredString(who: Who, obj: std.json.ObjectMap, what: []const u8, key: []const u8, diag: ?*Diagnostic) StoreError![]const u8 {
    const v = obj.get(key) orelse return who.broke(diag, "{s} has no \"{s}\"", .{ what, key });
    if (v != .string) return who.broke(diag, "{s}'s \"{s}\" is not a string", .{ what, key });
    return v.string;
}

pub fn isSafePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    if (std.mem.findAny(u8, path, "\\\x00") != null) return false;
    if (std.mem.eql(u8, path, marker_name) or (std.mem.startsWith(u8, path, marker_name) and path[marker_name.len] == '/')) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return false;
    }
    return true;
}

pub fn parseIntegrity(sri: []const u8) ?[64]u8 {
    const prefix = "sha512-";
    if (!std.mem.startsWith(u8, sri, prefix)) return null;
    const b64 = sri[prefix.len..];
    const decoder = std.base64.standard.Decoder;
    if (b64.len != comptime std.base64.standard.Encoder.calcSize(64)) return null;
    if ((decoder.calcSizeForSlice(b64) catch return null) != 64) return null;
    var out: [64]u8 = undefined;
    decoder.decode(&out, b64) catch return null;
    return out;
}

pub fn checkPlan(a: Allocator, who: Who, plan: Plan, lockfiles: []const []const u8, diag: ?*Diagnostic) (StoreError || Allocator.Error)!void {
    var total: usize = 0;
    for (plan.files) |f| total += f.contents.len;
    if (total > max_file_bytes_total) {
        who.report(diag, "the store's files hold {d} bytes; at most {d} are allowed", .{ total, max_file_bytes_total });
        return error.StoreTooLarge;
    }
    const Kind = enum { dest, file_dest, file };
    var paths: std.StringHashMapUnmanaged(Kind) = .empty;
    for (plan.archives) |ar| {
        if (!validate.isHttpUrl(ar.url)) {
            who.report(diag, "archive url {s} is not http or https", .{ar.url});
            return error.PluginProtocol;
        }
        if (ar.pinCount() != 1) {
            who.report(diag, "archive {s} needs exactly one of sha256, integrity and checked", .{ar.url});
            return error.PluginProtocol;
        }
        if (ar.checked) |text| {
            if (text.len == 0) return who.broke(diag, "archive {s} has an empty \"checked\"", .{ar.url});
            if (!plan.check) return who.broke(diag, "archive {s} is pinned by \"checked\", which needs \"check\": true", .{ar.url});
        } else if (ar.pin() == null) {
            if (ar.sha256) |hex|
                who.report(diag, "archive {s} has sha256 \"{s}\", which is not 64 lowercase hex digits", .{ ar.url, hex })
            else
                who.report(diag, "archive {s} has integrity \"{s}\", which is not \"sha512-\" and the base64 of 64 bytes", .{ ar.url, ar.pinText() });
            return error.PluginProtocol;
        }
        if (ar.format == .file and (ar.strip_components != 0 or ar.normalize))
            return who.broke(diag, "archive {s} has format \"file\", which needs strip_components 0 and normalize false", .{ar.url});
        for (lockfiles) |lock| {
            if (std.mem.find(u8, lock, ar.pinText()) != null) break;
        } else {
            if (lockfiles.len == 1)
                who.report(diag, "the plugin returned archive {s} with {s} {s}, which the lock file does not pin; refusing to download it", .{ ar.url, ar.pinName(), ar.pinText() })
            else
                who.report(diag, "the plugin returned archive {s} with {s} {s}, which none of the store's lock files pins; refusing to download it", .{ ar.url, ar.pinName(), ar.pinText() });
            return error.HashNotInLockfile;
        }
        if (!isSafePath(ar.dest)) {
            who.report(diag, "archive {s} has dest \"{f}\", which is not a safe relative path", .{ ar.url, std.zig.fmtString(ar.dest) });
            return error.UnsafeStorePath;
        }
        const gop = try paths.getOrPut(a, ar.dest);
        if (gop.found_existing) {
            who.report(diag, "two archives share dest \"{s}\"", .{ar.dest});
            return error.StorePathConflict;
        }
        gop.value_ptr.* = if (ar.format == .file) .file_dest else .dest;
    }
    for (plan.files) |f| {
        if (!isSafePath(f.path)) {
            who.report(diag, "file \"{f}\" is not a safe relative path", .{std.zig.fmtString(f.path)});
            return error.UnsafeStorePath;
        }
        const gop = try paths.getOrPut(a, f.path);
        if (gop.found_existing) {
            who.report(diag, "file \"{s}\" is listed twice or is an archive's dest", .{f.path});
            return error.StorePathConflict;
        }
        gop.value_ptr.* = .file;
    }
    var it = paths.iterator();
    while (it.next()) |kv| {
        const path = kv.key_ptr.*;
        var i: usize = 0;
        while (std.mem.findScalarPos(u8, path, i, '/')) |slash| : (i = slash + 1) {
            const kind = paths.get(path[0..slash]) orelse continue;
            if (kind == .dest and kv.value_ptr.* == .file) continue;
            who.report(diag, "\"{s}\" lies inside {s} \"{s}\"", .{ path, if (kind == .file) "file" else "archive dest", path[0..slash] });
            return error.StorePathConflict;
        }
    }
}

const testing = std.testing;

test "checkPlan accepts files inside an archive dest and pins in any lock file, and refuses unsafe, nested and clashing paths, pins no lock file holds, malformed checked and file archives and too many file bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const who: Who = .{ .store = "s", .plugin = "p" };
    const sha = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const sri = "sha512-" ++ @as([86]u8, @splat('A')) ++ "==";
    const lock = "pinned " ++ sha ++ "\nintegrity " ++ sri ++ "\n";
    const ar = struct {
        fn of(dest: []const u8) Archive {
            return .{ .url = "https://x/a.zip", .sha256 = sha, .format = .zip, .dest = dest };
        }
    }.of;
    const file = struct {
        fn of(path: []const u8) File {
            return .{ .path = path, .contents = "" };
        }
    }.of;

    try checkPlan(a, who, .{ .archives = &.{ ar("a/b"), ar("a/c"), ar("127.0.0.1:8443/acme/fake/1.0.0/linux_amd64") }, .files = &.{ file("a/d"), file("e") } }, &.{lock}, null);
    try checkPlan(a, who, .{ .archives = &.{ ar("a"), .{ .url = "https://x/b.tgz", .integrity = sri, .format = .tar_gz, .dest = "b" } }, .files = &.{ file("a/x"), file("a/y/z"), file("b/package.json") } }, &.{lock}, null);

    const Case = struct { plan: Plan, err: anyerror };
    const cases = [_]Case{
        .{ .plan = .{ .archives = &.{ar("")} }, .err = error.UnsafeStorePath },
        .{ .plan = .{ .archives = &.{ar("/abs")} }, .err = error.UnsafeStorePath },
        .{ .plan = .{ .archives = &.{ar("a/./b")} }, .err = error.UnsafeStorePath },
        .{ .plan = .{ .archives = &.{ar("a//b")} }, .err = error.UnsafeStorePath },
        .{ .plan = .{ .archives = &.{ar("a/")} }, .err = error.UnsafeStorePath },
        .{ .plan = .{ .files = &.{file("a\\b")} }, .err = error.UnsafeStorePath },
        .{ .plan = .{ .archives = &.{ar(".extracted/x")} }, .err = error.UnsafeStorePath },
        .{ .plan = .{ .files = &.{file(".extracted/x")} }, .err = error.UnsafeStorePath },
        .{ .plan = .{ .files = &.{file("a\x00b")} }, .err = error.UnsafeStorePath },
        .{ .plan = .{ .files = &.{file("..")} }, .err = error.UnsafeStorePath },
        .{ .plan = .{ .files = &.{file(marker_name)} }, .err = error.UnsafeStorePath },
        .{ .plan = .{ .archives = &.{ ar("a"), ar("a") } }, .err = error.StorePathConflict },
        .{ .plan = .{ .archives = &.{ ar("a"), ar("a/b") } }, .err = error.StorePathConflict },
        .{ .plan = .{ .archives = &.{ ar("a/b/c"), ar("a/b") } }, .err = error.StorePathConflict },
        .{ .plan = .{ .archives = &.{ar("a")}, .files = &.{file("a")} }, .err = error.StorePathConflict },
        .{ .plan = .{ .archives = &.{ar("a")}, .files = &.{ file("a/x"), file("a/x/y") } }, .err = error.StorePathConflict },
        .{ .plan = .{ .archives = &.{ar("a")}, .files = &.{ file("a/x"), file("a/x") } }, .err = error.StorePathConflict },
        .{ .plan = .{ .archives = &.{ar("a/b")}, .files = &.{file("a")} }, .err = error.StorePathConflict },
        .{ .plan = .{ .files = &.{ file("x"), file("x") } }, .err = error.StorePathConflict },
        .{ .plan = .{ .files = &.{ file("x"), file("x/y") } }, .err = error.StorePathConflict },
        .{ .plan = .{ .archives = &.{.{ .url = "file:///etc/a.zip", .sha256 = sha, .format = .zip, .dest = "a" }} }, .err = error.PluginProtocol },
        .{ .plan = .{ .archives = &.{.{ .url = "https://x/a.zip", .sha256 = "0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef", .format = .zip, .dest = "a" }} }, .err = error.PluginProtocol },
        .{ .plan = .{ .archives = &.{.{ .url = "https://x/a.zip", .format = .zip, .dest = "a" }} }, .err = error.PluginProtocol },
        .{ .plan = .{ .archives = &.{.{ .url = "https://x/a.zip", .sha256 = sha, .integrity = sri, .format = .zip, .dest = "a" }} }, .err = error.PluginProtocol },
        .{ .plan = .{ .archives = &.{.{ .url = "https://x/a.zip", .integrity = "sha512-AAAA", .format = .zip, .dest = "a" }} }, .err = error.PluginProtocol },
        .{ .plan = .{ .archives = &.{.{ .url = "https://x/a.zip", .integrity = "sha512-" ++ @as([85]u8, @splat('B')) ++ "A==", .format = .zip, .dest = "a" }} }, .err = error.HashNotInLockfile },
        .{ .plan = .{ .archives = &.{.{ .url = "https://x/a.zip", .integrity = "sha512-" ++ @as([85]u8, @splat('A')) ++ "Q==", .format = .zip, .dest = "a" }} }, .err = error.HashNotInLockfile },
    };
    for (cases) |c| try testing.expectError(c.err, checkPlan(a, who, c.plan, &.{lock}, null));

    const mod = struct {
        fn of(dest: []const u8, checked: []const u8, format: Format) Archive {
            return .{ .url = "https://x/m.mod", .checked = checked, .format = format, .dest = dest };
        }
    }.of;
    const locks: []const []const u8 = &.{ "m h1:pinned\n", lock };
    try checkPlan(a, who, .{ .check = true, .archives = &.{ mod("cache/m.mod", "h1:pinned", .file), mod("m", "h1:pinned", .zip), ar("n") }, .files = &.{ file("cache/m.info"), file("m/extra") } }, locks, null);
    const checked_cases = [_]Case{
        .{ .plan = .{ .archives = &.{mod("m", "h1:pinned", .zip)} }, .err = error.PluginProtocol },
        .{ .plan = .{ .check = true, .archives = &.{mod("m", "", .zip)} }, .err = error.PluginProtocol },
        .{ .plan = .{ .check = true, .archives = &.{mod("m", "h1:other", .zip)} }, .err = error.HashNotInLockfile },
        .{ .plan = .{ .check = true, .archives = &.{.{ .url = "https://x/m.mod", .checked = "h1:pinned", .sha256 = sha, .format = .zip, .dest = "m" }} }, .err = error.PluginProtocol },
        .{ .plan = .{ .check = true, .archives = &.{mod("f", "h1:pinned", .file)}, .files = &.{file("f/x")} }, .err = error.StorePathConflict },
        .{ .plan = .{ .check = true, .archives = &.{mod("f", "h1:pinned", .file)}, .files = &.{file("f")} }, .err = error.StorePathConflict },
        .{ .plan = .{ .check = true, .archives = &.{ mod("f", "h1:pinned", .file), ar("f/y") } }, .err = error.StorePathConflict },
        .{ .plan = .{ .check = true, .archives = &.{ ar("d"), mod("d/m.mod", "h1:pinned", .file) } }, .err = error.StorePathConflict },
        .{ .plan = .{ .archives = &.{.{ .url = "https://x/f", .sha256 = sha, .format = .file, .strip_components = 1, .dest = "f" }} }, .err = error.PluginProtocol },
        .{ .plan = .{ .archives = &.{.{ .url = "https://x/f", .sha256 = sha, .format = .file, .normalize = true, .dest = "f" }} }, .err = error.PluginProtocol },
    };
    for (checked_cases) |c| try testing.expectError(c.err, checkPlan(a, who, c.plan, locks, null));

    const big = try a.alloc(u8, max_file_bytes_total + 1);
    @memset(big, 'x');
    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.StoreTooLarge, checkPlan(a, who, .{ .files = &.{.{ .path = "big", .contents = big }} }, &.{lock}, &diag));
    try testing.expectEqualStrings("store \"s\" (plugin \"p\"): the store's files hold 16777217 bytes; at most 16777216 are allowed", diag.get().?);
}

test "parseReply reads each reply kind and names what breaks the protocol" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const who: Who = .{ .store = "s", .plugin = "p" };
    const sri = "sha512-" ++ @as([86]u8, @splat('A')) ++ "==";

    const fetch = try parseReply(a, who, "{\"protocol\":3,\"fetch\":[\"https://a\",\"http://b\"]}", null);
    try testing.expectEqualStrings("http://b", fetch.fetch[1]);
    try testing.expectEqualStrings("down", (try parseReply(a, who, "{\"protocol\":3,\"error\":\"down\"}", null)).failed);
    try testing.expectEqual(@as(usize, 0), (try parseReply(a, who, "{\"protocol\":3,\"ok\":true}", null)).ok.len);
    const verified = (try parseReply(a, who, "{\"protocol\":3,\"ok\":true,\"verified\":[\"a/b\",\"c\"]}", null)).ok;
    try testing.expectEqual(@as(usize, 2), verified.len);
    try testing.expectEqualStrings("c", verified[1]);
    const checked = (try parseReply(a, who, "{\"protocol\":3,\"store\":{\"archives\":[{\"url\":\"https://x/m.mod\",\"checked\":\"h1:x\",\"format\":\"file\",\"dest\":\"m.mod\"}],\"check\":true}}", null)).store;
    try testing.expectEqual(Format.file, checked.archives[0].format);
    try testing.expectEqualStrings("h1:x", checked.archives[0].checked.?);
    try testing.expect(checked.archives[0].sha256 == null and checked.archives[0].integrity == null);
    const store = (try parseReply(a, who,
        \\{"protocol":3,"store":{"archives":[{"url":"https://x/a.tgz","sha256":"aa","format":"tar_gz","strip_components":2,"dest":"a"},
        \\ {"url":"https://x/b.tgz","integrity":"
    ++ sri ++
        \\","format":"tar_gz","dest":"b","normalize":true}],
        \\ "files":[{"path":"f","contents":"c","executable":true}],"check":true,"read_only":false}}
    , null)).store;
    try testing.expectEqual(Format.tar_gz, store.archives[0].format);
    try testing.expectEqual(@as(u32, 2), store.archives[0].strip_components);
    try testing.expectEqualStrings("aa", store.archives[0].sha256.?);
    try testing.expect(store.archives[0].integrity == null);
    try testing.expect(!store.archives[0].normalize);
    try testing.expect(store.archives[1].sha256 == null);
    try testing.expectEqualStrings(sri, store.archives[1].integrity.?);
    try testing.expect(store.archives[1].normalize);
    try testing.expect(store.files[0].executable);
    try testing.expect(store.check);
    try testing.expect(!store.read_only);
    const bare = (try parseReply(a, who, "{\"protocol\":3,\"store\":{}}", null)).store;
    try testing.expectEqual(@as(usize, 0), bare.archives.len);
    try testing.expect(!bare.check);
    try testing.expect(bare.read_only);

    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();
    const archive_with = struct {
        fn of(comptime fields: []const u8) []const u8 {
            return "{\"protocol\":3,\"store\":{\"archives\":[{\"url\":\"u\",\"format\":\"zip\",\"dest\":\"d\"" ++ fields ++ "}]}}";
        }
    }.of;
    const Case = struct { json: []const u8, msg: []const u8 };
    for ([_]Case{
        .{ .json = "nope", .msg = "the reply is not JSON" },
        .{ .json = "[]", .msg = "the reply is not a JSON object" },
        .{ .json = "{\"protocol\":1,\"ok\":true}", .msg = "the reply's protocol is not 3" },
        .{ .json = "{\"protocol\":3}", .msg = "the reply has none of \"fetch\", \"store\", \"ok\" or \"error\"" },
        .{ .json = "{\"protocol\":3,\"ok\":false}", .msg = "\"ok\" is not true" },
        .{ .json = "{\"protocol\":3,\"fetch\":[1]}", .msg = "a \"fetch\" entry is not a string" },
        .{ .json = "{\"protocol\":3,\"fetch\":[],\"store\":{}}", .msg = "the reply has more than one of \"fetch\", \"store\", \"ok\" and \"error\"" },
        .{ .json = "{\"protocol\":3,\"ok\":true,\"error\":\"x\"}", .msg = "the reply has more than one of \"fetch\", \"store\", \"ok\" and \"error\"" },
        .{ .json = "{\"protocol\":3,\"store\":{\"archives\":[{\"url\":\"u\",\"sha256\":\"s\",\"format\":\"rar\",\"dest\":\"d\"}]}}", .msg = "archive format \"rar\" is not zip, tar, tar_gz, tar_xz, tar_zst or file" },
        .{ .json = archive_with(",\"sha256\":\"s\",\"strip_components\":17"), .msg = "an archive's \"strip_components\" is not an integer from 0 to 16" },
        .{ .json = archive_with(""), .msg = "an archive has none of \"sha256\", \"integrity\" and \"checked\"; it needs exactly one" },
        .{ .json = archive_with(",\"sha256\":\"s\",\"integrity\":\"" ++ sri ++ "\""), .msg = "an archive has more than one of \"sha256\", \"integrity\" and \"checked\"; it needs exactly one" },
        .{ .json = archive_with(",\"integrity\":\"sha256-AAAA\""), .msg = "archive integrity \"sha256-AAAA\" is not \"sha512-\" and the base64 of 64 bytes" },
        .{ .json = archive_with(",\"integrity\":\"sha512-AAAA\""), .msg = "archive integrity \"sha512-AAAA\" is not \"sha512-\" and the base64 of 64 bytes" },
        .{ .json = archive_with(",\"integrity\":\"sha512-" ++ @as([86]u8, @splat('!')) ++ "==\""), .msg = "archive integrity \"sha512-" ++ @as([86]u8, @splat('!')) ++ "==\" is not \"sha512-\" and the base64 of 64 bytes" },
        .{ .json = archive_with(",\"integrity\":7"), .msg = "an archive's \"integrity\" is not a string" },
        .{ .json = archive_with(",\"checked\":\"\""), .msg = "an archive's \"checked\" is empty" },
        .{ .json = archive_with(",\"checked\":[]"), .msg = "an archive's \"checked\" is not a string" },
        .{ .json = archive_with(",\"sha256\":\"s\",\"checked\":\"h1:x\""), .msg = "an archive has more than one of \"sha256\", \"integrity\" and \"checked\"; it needs exactly one" },
        .{ .json = "{\"protocol\":3,\"ok\":true,\"verified\":\"a\"}", .msg = "\"verified\" is not an array" },
        .{ .json = "{\"protocol\":3,\"ok\":true,\"verified\":[1]}", .msg = "a \"verified\" entry is not a string" },
        .{ .json = archive_with(",\"sha256\":\"s\",\"normalize\":\"yes\""), .msg = "an archive's \"normalize\" is not a boolean" },
        .{ .json = "{\"protocol\":3,\"store\":{\"read_only\":0}}", .msg = "the store's \"read_only\" is not a boolean" },
        .{ .json = "{\"protocol\":3,\"store\":{\"check\":null}}", .msg = "the store's \"check\" is not a boolean" },
        .{ .json = "{\"protocol\":3,\"store\":{\"files\":[{\"path\":\"p\",\"contents\":\"\",\"executable\":1}]}}", .msg = "a file's \"executable\" is not a boolean" },
        .{ .json = "{\"protocol\":3,\"store\":{\"files\":[{\"path\":\"p\"}]}}", .msg = "a file has no \"contents\"" },
    }) |c| {
        try testing.expectError(error.PluginProtocol, parseReply(a, who, c.json, &diag));
        const prefix = "store \"s\" (plugin \"p\"): broke store protocol 3: ";
        const got = diag.get().?;
        try testing.expect(std.mem.startsWith(u8, got, prefix));
        try testing.expectEqualStrings(c.msg, got[prefix.len..]);
    }
}

test "store and check requests carry every lock file in order, the platform, the round and the responses or listing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req: Request = .{ .store = "tf", .lockfiles = &.{ .{ .path = "infra/.terraform.lock.hcl", .contents = "provider \"x\" {}\n" }, .{ .path = "infra/b.lock", .contents = "b" } }, .os = "linux", .arch = "aarch64" };
    try testing.expectEqualStrings(
        \\{"protocol":3,"request":"store","store":"tf","lockfiles":[{"path":"infra/.terraform.lock.hcl","contents":"provider \"x\" {}\n"},{"path":"infra/b.lock","contents":"b"}],"platform":{"os":"linux","arch":"aarch64"},"round":0,"responses":[]}
    , try req.storeJson(a, 0, &.{}));
    try testing.expectEqualStrings(
        \\{"protocol":3,"request":"store","store":"tf","lockfiles":[{"path":"infra/.terraform.lock.hcl","contents":"provider \"x\" {}\n"},{"path":"infra/b.lock","contents":"b"}],"platform":{"os":"linux","arch":"aarch64"},"round":1,"responses":[{"url":"https://r/i","status":404,"body":"gone"}]}
    , try req.storeJson(a, 1, &.{.{ .url = "https://r/i", .status = 404, .body = "gone" }}));
    try testing.expectEqualStrings(
        \\{"protocol":3,"request":"check","store":"tf","lockfiles":[{"path":"infra/.terraform.lock.hcl","contents":"provider \"x\" {}\n"},{"path":"infra/b.lock","contents":"b"}],"platform":{"os":"linux","arch":"aarch64"},"round":2,"listing":[{"path":"a/b","sha256":"00","executable":true}]}
    , try req.checkJson(a, 2, &.{.{ .path = "a/b", .sha256 = "00", .executable = true }}));
}
