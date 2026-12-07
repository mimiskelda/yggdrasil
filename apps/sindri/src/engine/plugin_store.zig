const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const local_cas = @import("../cas/local_cas.zig");
const fetch_mod = @import("../cas/fetch.zig");
const digest_mod = @import("../cas/digest.zig");
const workspace_mod = @import("../loader/workspace.zig");
const wasm_host = @import("../roc_host/wasm_host.zig");
const rule_cache = @import("../roc_host/rule_cache.zig");
const diagnostic = @import("diagnostic.zig");
const archive = @import("archive.zig");
const externals = @import("externals.zig");
const package_store = @import("package_store.zig");
const plugin = @import("plugin.zig");

const Diagnostic = diagnostic.Diagnostic;
const Digest = digest_mod.Digest;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const protocol_version = plugin.store_protocol_version;
pub const entry = plugin.Capability.entryPoint(.store);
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
    PluginModuleMissing,
    PluginModuleChanged,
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

pub const InstallSpec = struct {
    name: []const u8,
    plugin: []const u8,
    module: workspace_mod.PluginModule,
    module_sha256: [32]u8,
    lockfile: []const u8,
    lockfile_sha256: [32]u8,
    os: []const u8,
    arch: []const u8,
    dest_rel: []const u8,
    marker: []const u8,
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

    fn broke(w: Who, diag: ?*Diagnostic, comptime fmt: []const u8, args: anytype) error{PluginProtocol} {
        w.report(diag, std.fmt.comptimePrint("broke store protocol {d}: ", .{protocol_version}) ++ fmt, args);
        return error.PluginProtocol;
    }
};

pub const Archive = struct {
    url: []const u8,
    sha256: []const u8,
    format: archive.Format,
    strip_components: u32 = 0,
    dest: []const u8,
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
};

pub const Reply = union(enum) {
    fetch: []const []const u8,
    store: Plan,
    ok,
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

const LockfileJson = struct { path: []const u8, contents: []const u8 };
const PlatformJson = struct { os: []const u8, arch: []const u8 };

pub const Request = struct {
    store: []const u8,
    lockfile_path: []const u8,
    lockfile: []const u8,
    os: []const u8,
    arch: []const u8,

    pub fn storeJson(r: Request, a: Allocator, round: u32, responses: []const Response) Allocator.Error![]u8 {
        return std.json.Stringify.valueAlloc(a, .{
            .protocol = protocol_version,
            .request = "store",
            .store = r.store,
            .lockfile = LockfileJson{ .path = r.lockfile_path, .contents = r.lockfile },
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
            .lockfile = LockfileJson{ .path = r.lockfile_path, .contents = r.lockfile },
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
        return .ok;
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
        const format_name = try requiredString(who, o, "archive", "format", diag);
        const strip = o.get("strip_components") orelse std.json.Value{ .integer = 0 };
        if (strip != .integer or strip.integer < 0 or strip.integer > max_strip_components)
            return who.broke(diag, "an archive's \"strip_components\" is not an integer from 0 to {d}", .{max_strip_components});
        out.* = .{
            .url = try requiredString(who, o, "archive", "url", diag),
            .sha256 = try requiredString(who, o, "archive", "sha256", diag),
            .format = std.meta.stringToEnum(archive.Format, format_name) orelse
                return who.broke(diag, "archive format \"{s}\" is not zip, tar, tar_gz, tar_xz or tar_zst", .{format_name}),
            .strip_components = @intCast(strip.integer),
            .dest = try requiredString(who, o, "archive", "dest", diag),
        };
    }
    const files = try a.alloc(File, files_v.len);
    for (files_v, files) |v, *out| {
        if (v != .object) return who.broke(diag, "a \"files\" entry is not an object", .{});
        const o = v.object;
        const exec = o.get("executable") orelse std.json.Value{ .bool = false };
        if (exec != .bool) return who.broke(diag, "a file's \"executable\" is not a boolean", .{});
        out.* = .{
            .path = try requiredString(who, o, "file", "path", diag),
            .contents = try requiredString(who, o, "file", "contents", diag),
            .executable = exec.bool,
        };
    }
    const check = obj.get("check") orelse std.json.Value{ .bool = false };
    if (check != .bool) return who.broke(diag, "\"check\" is not a boolean", .{});
    return .{ .archives = archives, .files = files, .check = check.bool };
}

fn optionalArray(who: Who, obj: std.json.ObjectMap, key: []const u8, diag: ?*Diagnostic) StoreError![]const std.json.Value {
    const v = obj.get(key) orelse return &.{};
    if (v != .array) return who.broke(diag, "\"{s}\" is not an array", .{key});
    return v.array.items;
}

fn requiredString(who: Who, obj: std.json.ObjectMap, what: []const u8, key: []const u8, diag: ?*Diagnostic) StoreError![]const u8 {
    const v = obj.get(key) orelse return who.broke(diag, "a {s} has no \"{s}\"", .{ what, key });
    if (v != .string) return who.broke(diag, "a {s}'s \"{s}\" is not a string", .{ what, key });
    return v.string;
}

pub fn isHttpUrl(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://");
}

pub fn isSafePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    if (std.mem.findAny(u8, path, "\\:\x00") != null) return false;
    if (std.mem.eql(u8, path, externals.marker_name) or (std.mem.startsWith(u8, path, externals.marker_name) and path[externals.marker_name.len] == '/')) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) return false;
    }
    return true;
}

fn isLowerHex64(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

pub fn checkPlan(a: Allocator, who: Who, plan: Plan, lockfile: []const u8, diag: ?*Diagnostic) (StoreError || Allocator.Error)!void {
    var total: usize = 0;
    for (plan.files) |f| total += f.contents.len;
    if (total > max_file_bytes_total) {
        who.report(diag, "the store's files hold {d} bytes; at most {d} are allowed", .{ total, max_file_bytes_total });
        return error.StoreTooLarge;
    }
    const Kind = enum { dest, file };
    var paths: std.StringHashMapUnmanaged(Kind) = .empty;
    for (plan.archives) |ar| {
        if (!isHttpUrl(ar.url)) {
            who.report(diag, "archive url {s} is not http or https", .{ar.url});
            return error.PluginProtocol;
        }
        if (!isLowerHex64(ar.sha256)) {
            who.report(diag, "archive {s} has sha256 \"{s}\", which is not 64 lowercase hex digits", .{ ar.url, ar.sha256 });
            return error.PluginProtocol;
        }
        if (std.mem.indexOf(u8, lockfile, ar.sha256) == null) {
            who.report(diag, "the plugin returned archive {s} with sha256 {s}, which the lock file does not pin; refusing to download it", .{ ar.url, ar.sha256 });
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
        gop.value_ptr.* = .dest;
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
            who.report(diag, "\"{s}\" lies inside {s} \"{s}\"", .{ path, if (kind == .dest) "archive dest" else "file", path[0..slash] });
            return error.StorePathConflict;
        }
    }
}

pub fn listStore(io: Io, gpa: Allocator, a: Allocator, dir: Io.Dir) ![]const ListingEntry {
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    var out: std.ArrayList(ListingEntry) = .empty;
    while (try walker.next(io)) |e| {
        if (e.kind != .file) continue;
        var file = try e.dir.openFile(io, e.basename, .{});
        defer file.close(io);
        var h = Sha256.init(.{});
        var chunk: [64 * 1024]u8 = undefined;
        var off: u64 = 0;
        while (true) {
            const n = try file.readPositional(io, &.{&chunk}, off);
            if (n == 0) break;
            h.update(chunk[0..n]);
            off += n;
        }
        const st = try file.stat(io);
        const path = try a.dupe(u8, e.path);
        if (Io.Dir.path.sep != '/') std.mem.replaceScalar(u8, path, Io.Dir.path.sep, '/');
        try out.append(a, .{
            .path = path,
            .sha256 = try a.dupe(u8, &std.fmt.bytesToHex(h.finalResult(), .lower)),
            .executable = Io.File.Permissions.has_executable_bit and st.permissions.toMode() & 0o111 != 0,
        });
    }
    std.mem.sort(ListingEntry, out.items, {}, struct {
        fn lt(_: void, x: ListingEntry, y: ListingEntry) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.lt);
    return out.items;
}

pub fn install(io: Io, gpa: Allocator, ws_root: []const u8, cas: *local_cas.LocalCas, spec: InstallSpec, diag: ?*Diagnostic) !void {
    const ctx: Fill = .{ .io = io, .gpa = gpa, .cas = cas, .spec = spec, .diag = diag };
    try package_store.install(io, gpa, ws_root, cas.store_path, .{
        .what = "store",
        .name = spec.name,
        .dest_rel = spec.dest_rel,
        .marker = spec.marker,
        .read_only = true,
    }, &ctx, Fill.run, diag);
}

const Fill = struct {
    io: Io,
    gpa: Allocator,
    cas: *local_cas.LocalCas,
    spec: InstallSpec,
    diag: ?*Diagnostic,

    fn who(f: *const Fill) Who {
        return .{ .store = f.spec.name, .plugin = f.spec.plugin };
    }

    fn run(f: *const Fill, ws_dir: Io.Dir, store: Io.Dir) !void {
        var arena_state = std.heap.ArenaAllocator.init(f.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const spec = f.spec;
        const lock = try package_store.readLockfile(f.io, a, ws_dir, "store", spec.name, spec.lockfile, spec.lockfile_sha256, f.diag);
        if (!std.unicode.utf8ValidateSlice(lock)) {
            f.who().report(f.diag, "lock file {s} is not UTF-8 text", .{spec.lockfile});
            return error.LockfileNotUtf8;
        }

        var host = try wasm_host.WasmHost.init(f.gpa);
        defer host.deinit();
        var engine = try rule_cache.RuleEngine.init(f.io, f.gpa, f.cas, &host);
        defer engine.deinit();
        const module = try f.loadModule(a, ws_dir, &engine);
        const caps = try plugin.query(a, &host, module, spec.plugin, f.diag);
        try plugin.require(caps, spec.plugin, .store, protocol_version, f.diag);

        const req: Request = .{ .store = spec.name, .lockfile_path = spec.lockfile, .lockfile = lock, .os = spec.os, .arch = spec.arch };
        var round: u32 = 0;
        var responses: []const Response = &.{};
        const plan = while (true) : (round += 1) {
            switch (try f.call(a, &host, module, try req.storeJson(a, round, responses))) {
                .fetch => |urls| {
                    if (round >= max_fetch_rounds) {
                        f.who().report(f.diag, "asked to fetch in round {d}; at most {d} fetch rounds are allowed", .{ round, max_fetch_rounds });
                        return error.TooManyFetchRounds;
                    }
                    if (urls.len > max_urls_per_round) {
                        f.who().report(f.diag, "asked to fetch {d} URLs in round {d}; at most {d} are allowed", .{ urls.len, round, max_urls_per_round });
                        return error.TooManyUrls;
                    }
                    for (urls) |u| if (!isHttpUrl(u)) {
                        f.who().report(f.diag, "asked to fetch {s}, which is not http or https", .{u});
                        return error.PluginProtocol;
                    };
                    responses = try f.fetchAll(a, urls);
                },
                .store => |p| break p,
                .ok => return f.who().broke(f.diag, "replied \"ok\" to a store request", .{}),
                .failed => |msg| {
                    f.who().report(f.diag, "{s}", .{msg});
                    return error.PluginFailed;
                },
            }
        };
        try checkPlan(a, f.who(), plan, lock, f.diag);
        try f.unpack(plan.archives, store);
        for (plan.files) |file| {
            if (Io.Dir.path.dirname(file.path)) |parent| try store.createDirPath(f.io, parent);
            try store.writeFile(f.io, .{
                .sub_path = file.path,
                .data = file.contents,
                .flags = .{ .permissions = if (file.executable) .executable_file else .default_file },
            });
        }
        if (!plan.check) return;
        const list = try listStore(f.io, f.gpa, a, store);
        switch (try f.call(a, &host, module, try req.checkJson(a, round + 1, list))) {
            .ok => {},
            .failed => |msg| {
                f.who().report(f.diag, "check failed: {s}", .{msg});
                return error.StoreCheckFailed;
            },
            else => return f.who().broke(f.diag, "replied to a check request with neither \"ok\" nor \"error\"", .{}),
        }
    }

    fn call(f: *const Fill, a: Allocator, host: *wasm_host.WasmHost, module: *wasm_host.Module, request: []const u8) !Reply {
        var local = Diagnostic.init(f.gpa);
        defer local.deinit();
        const out = host.callEntry(a, module, entry, request, &local) catch |err| {
            f.who().report(f.diag, "{s} failed: {s}", .{ entry, local.get() orelse @errorName(err) });
            return switch (err) {
                error.RuleFailed, error.WasmTrap => error.PluginTrapped,
                else => err,
            };
        };
        return parseReply(a, f.who(), out, f.diag);
    }

    fn loadModule(f: *const Fill, a: Allocator, ws_dir: Io.Dir, engine: *rule_cache.RuleEngine) !*wasm_host.Module {
        const spec = f.spec;
        const digest: Digest = switch (spec.module) {
            .path => |path| blk: {
                const bytes = ws_dir.readFileAlloc(f.io, path, a, .unlimited) catch |err| {
                    f.who().report(f.diag, "cannot read the plugin module {s}: {s}", .{ path, @errorName(err) });
                    return error.PluginModuleMissing;
                };
                var h: [32]u8 = undefined;
                Sha256.hash(bytes, &h, .{});
                if (!std.mem.eql(u8, &h, &spec.module_sha256)) {
                    f.who().report(f.diag, "the plugin module {s} changed during the build; run it again", .{path});
                    return error.PluginModuleChanged;
                }
                break :blk try f.cas.putBytes(f.io, bytes);
            },
            .http => |pin| blk: {
                var fetcher = fetch_mod.Fetcher.init(f.io, a, f.cas);
                const fetched = fetcher.fetchHttpArchive(.{ .name = spec.plugin, .url = pin.url, .sha256 = pin.sha256 }) catch |err| {
                    if (err == error.HashMismatch)
                        f.who().report(f.diag, "the plugin module {s} does not match its pinned sha256 {s}; it was not used or cached", .{ pin.url, pin.sha256 })
                    else
                        f.who().report(f.diag, "failed to fetch the plugin module {s}: {s}{f}", .{ pin.url, @errorName(err), fetcher.last_failure });
                    return err;
                };
                _ = f.cas.getBytesByHash(f.io, a, fetched.digest.hash) catch |err| {
                    if (err == error.CorruptBlob) f.cas.blobs_dir.deleteFile(f.io, &fetched.digest.toHex()) catch {};
                    f.who().report(f.diag, "cannot read the cached plugin module {s}: {s}", .{ pin.url, @errorName(err) });
                    return err;
                };
                break :blk fetched.digest;
            },
            .label => |label| {
                f.who().report(f.diag, "the plugin module is the label {s}; a store needs its plugin pinned by url=/sha256= or a workspace file path", .{label});
                return error.PluginModuleUnsupported;
            },
        };
        return engine.loadModule(digest, f.diag) catch |err| {
            if (f.diag) |d| f.who().report(d, "{s}", .{d.get() orelse @errorName(err)});
            return err;
        };
    }

    const FetchJob = struct {
        url: []const u8,
        status: u16 = 0,
        body: ?[]u8 = null,
        err: ?anyerror = null,
        failure: fetch_mod.Failure = .{},
    };

    fn fetchOne(f: *const Fill, job: *FetchJob) !void {
        var fetcher = fetch_mod.Fetcher.init(f.io, f.gpa, f.cas);
        const res = fetcher.fetchResponse(job.url, max_body_bytes) catch |err| {
            job.failure = fetcher.last_failure;
            return err;
        };
        job.status = res.status;
        job.body = res.body;
    }

    fn fetchAll(f: *const Fill, a: Allocator, urls: []const []const u8) ![]const Response {
        const jobs = try a.alloc(FetchJob, urls.len);
        for (jobs, urls) |*j, u| j.* = .{ .url = u };
        defer for (jobs) |j| if (j.body) |b| f.gpa.free(b);
        try package_store.forEachParallel(FetchJob, jobs, f, fetchOne);
        const out = try a.alloc(Response, jobs.len);
        for (jobs, out) |j, *r| {
            if (j.err) |err| {
                if (err == error.ResponseTooLarge)
                    f.who().report(f.diag, "the response from {s} is larger than {d} bytes", .{ j.url, max_body_bytes })
                else
                    f.who().report(f.diag, "failed to fetch {s}: {s}{f}", .{ j.url, @errorName(err), j.failure });
                return err;
            }
            const body = j.body orelse "";
            if (!std.unicode.utf8ValidateSlice(body)) {
                f.who().report(f.diag, "the response from {s} is not UTF-8 text", .{j.url});
                return error.ResponseNotUtf8;
            }
            r.* = .{ .url = j.url, .status = j.status, .body = try a.dupe(u8, body) };
        }
        return out;
    }

    const ArchiveJob = struct {
        archive: Archive,
        err: ?anyerror = null,
        failure: fetch_mod.Failure = .{},
        step: []const u8 = "",
    };

    const Unpack = struct { fill: *const Fill, store: Io.Dir };

    fn unpack(f: *const Fill, archives: []const Archive, store: Io.Dir) !void {
        const jobs = try f.gpa.alloc(ArchiveJob, archives.len);
        defer f.gpa.free(jobs);
        for (jobs, archives) |*j, ar| j.* = .{ .archive = ar };
        const ctx: Unpack = .{ .fill = f, .store = store };
        try package_store.forEachParallel(ArchiveJob, jobs, &ctx, unpackOne);
        for (jobs) |j| {
            const err = j.err orelse continue;
            if (err == error.HashMismatch)
                f.who().report(f.diag, "{s} does not match sha256 {s} from the lock file", .{ j.archive.url, j.archive.sha256 })
            else
                f.who().report(f.diag, "failed to {s} {s} into {s}: {s}{f}", .{ j.step, j.archive.url, j.archive.dest, @errorName(err), j.failure });
            return err;
        }
    }

    fn unpackOne(u: *const Unpack, job: *ArchiveJob) !void {
        const f = u.fill;
        const io = f.io;
        const ar = job.archive;
        const hash = try Digest.parseHexHash(ar.sha256);

        job.step = "fetch";
        var blob = f.cas.statHash(io, hash) orelse try f.fetchVerified(ar.url, hash, &job.failure);

        job.step = "verify";
        var file = try package_store.openVerified(io, f.cas, blob, Sha256, hash) orelse retry: {
            const hex = blob.toHex();
            f.cas.blobs_dir.deleteFile(io, &hex) catch {};
            blob = try f.fetchVerified(ar.url, hash, &job.failure);
            break :retry try package_store.openVerified(io, f.cas, blob, Sha256, hash) orelse return error.HashMismatch;
        };
        defer file.close(io);

        job.step = "unpack";
        try u.store.createDirPath(io, ar.dest);
        var dest = try u.store.openDir(io, ar.dest, .{});
        defer dest.close(io);
        var read_buf: [64 * 1024]u8 = undefined;
        var reader = file.reader(io, &read_buf);
        try archive.extractWith(io, f.gpa, &reader, ar.format, dest, null, .{ .strip_components = ar.strip_components });
    }

    fn fetchVerified(f: *const Fill, url: []const u8, hash: [32]u8, failure: *fetch_mod.Failure) !Digest {
        var fetcher = fetch_mod.Fetcher.init(f.io, f.gpa, f.cas);
        var attempt: usize = 1;
        while (true) : (attempt += 1) {
            if (fetcher.fetchPinned(url, Sha256, hash)) |d| return d else |err| switch (err) {
                error.HashMismatch, error.OutOfMemory => return err,
                else => if (attempt == package_store.fetch_attempts) {
                    failure.* = fetcher.last_failure;
                    failure.attempts = attempt;
                    return err;
                },
            }
        }
    }
};

const testing = std.testing;
const store_fixture = @import("store_fixture_plugin");
const sync_fixture = @import("sync_fixture_resolver");
const TestRegistry = package_store.TestRegistry;
const TestWorkspace = package_store.TestWorkspace;

fn sha256Of(bytes: []const u8) [32]u8 {
    var h: [32]u8 = undefined;
    Sha256.hash(bytes, &h, .{});
    return h;
}

const Registry = struct {
    gpa: Allocator,
    server: Io.net.Server,
    base: []u8,
    alpha: []u8,
    beta: []u8,
    index: []u8,

    fn init(gpa: Allocator) !Registry {
        const io = testing.io;
        const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var server = try addr.listen(io, .{ .reuse_address = true });
        errdefer server.deinit(io);
        const base = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
        errdefer gpa.free(base);
        const alpha = try archive.buildArchive(gpa, .zip, &.{
            .{ .name = "alpha-1.0/bin/alpha", .data = "#!/bin/sh\necho alpha\n", .mode = 0o755 },
            .{ .name = "alpha-1.0/README", .data = "alpha" },
        });
        errdefer gpa.free(alpha);
        const beta = try archive.buildArchive(gpa, .zip, &.{.{ .name = "beta-2.0/lib/beta.txt", .data = "beta" }});
        errdefer gpa.free(beta);
        const index = try std.fmt.allocPrint(gpa, "{{\"alpha\":\"{s}/alpha.zip\",\"beta\":\"{s}/beta.zip\"}}", .{ base, base });
        return .{ .gpa = gpa, .server = server, .base = base, .alpha = alpha, .beta = beta, .index = index };
    }

    fn deinit(r: *Registry) void {
        r.server.deinit(testing.io);
        for ([_][]u8{ r.base, r.alpha, r.beta, r.index }) |b| r.gpa.free(b);
    }

    fn lock(r: *const Registry, pkgs: []const []const u8, mode: []const u8) ![]u8 {
        var out: Io.Writer.Allocating = .init(r.gpa);
        defer out.deinit();
        try out.writer.print("base {s}\n", .{r.base});
        for (pkgs) |p| {
            const bytes = if (std.mem.eql(u8, p, "alpha")) r.alpha else r.beta;
            try out.writer.print("pkg {s} {s}\n", .{ p, &std.fmt.bytesToHex(sha256Of(bytes), .lower) });
        }
        if (mode.len > 0) try out.writer.print("mode {s}\n", .{mode});
        return out.toOwnedSlice();
    }

    fn serve(r: *Registry, requests: usize, routes: []const TestRegistry.Route, call: InstallCall) !usize {
        var reg: TestRegistry = .{ .server = r.server, .io = testing.io, .requests = requests, .routes = routes };
        const t = try std.Thread.spawn(.{}, TestRegistry.run, .{&reg});
        const result = call.run();
        const served = reg.served.load(.monotonic);
        if (served < requests) {
            const addr = Io.net.IpAddress.parseIp4("127.0.0.1", r.server.socket.address.getPort()) catch unreachable;
            if (addr.connect(testing.io, .{ .mode = .stream })) |s| s.close(testing.io) else |_| {}
        }
        t.join();
        try result;
        return served;
    }
};

const Workspace = struct {
    ws: TestWorkspace,
    spec: InstallSpec,

    fn init(gpa: Allocator, lock: []const u8, module: []const u8) !Workspace {
        var ws = try TestWorkspace.init(gpa, "registry.lock", lock);
        errdefer ws.deinit(gpa);
        try ws.tmp.dir.writeFile(testing.io, .{ .sub_path = "plugin.wasm", .data = module });
        return .{ .ws = ws, .spec = .{
            .name = "pkgs",
            .plugin = "fixture",
            .module = .{ .path = "plugin.wasm" },
            .module_sha256 = sha256Of(module),
            .lockfile = "registry.lock",
            .lockfile_sha256 = sha256Of(lock),
            .os = "linux",
            .arch = "x86_64",
            .dest_rel = "toolchains/store",
            .marker = "store-key",
        } };
    }

    fn deinit(w: *Workspace) void {
        w.ws.deinit(testing.allocator);
    }

    fn installStore(w: *Workspace, diag: ?*Diagnostic) !void {
        return install(testing.io, testing.allocator, w.ws.root, &w.ws.cas, w.spec, diag);
    }

    fn published(w: *Workspace) bool {
        _ = w.ws.store.statFile(testing.io, w.spec.dest_rel, .{}) catch return false;
        return true;
    }
};

const InstallCall = struct {
    w: *Workspace,
    diag: ?*Diagnostic = null,
    expect: ?anyerror = null,

    fn run(c: InstallCall) !void {
        if (c.expect) |e| return testing.expectError(e, c.w.installStore(c.diag));
        try c.w.installStore(c.diag);
    }
};

test "install lays out a store from a plugin's registry replies, verified and read-only, and reinstalls from the CAS" {
    const gpa = testing.allocator;
    const io = testing.io;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const lock = try reg.lock(&.{ "alpha", "beta" }, "");
    defer gpa.free(lock);
    var w = try Workspace.init(gpa, lock, store_fixture.wasm);
    defer w.deinit();
    const module_url = try std.fmt.allocPrint(gpa, "{s}/plugin.wasm", .{reg.base});
    defer gpa.free(module_url);
    const module_hex = std.fmt.bytesToHex(sha256Of(store_fixture.wasm), .lower);
    w.spec.module = .{ .http = .{ .url = module_url, .sha256 = &module_hex } };
    const routes = [_]TestRegistry.Route{
        .{ .path = "/plugin.wasm", .body = store_fixture.wasm },
        .{ .path = "/index.json", .body = reg.index },
        .{ .path = "/alpha.zip", .body = reg.alpha },
        .{ .path = "/beta.zip", .body = reg.beta },
    };
    try testing.expectEqual(@as(usize, 4), try reg.serve(4, &routes, .{ .w = &w }));

    var store = try w.ws.store.openDir(io, w.spec.dest_rel, .{});
    defer store.close(io);
    const Expect = struct { path: []const u8, data: []const u8, mode: u32 };
    for ([_]Expect{
        .{ .path = "pkgs/alpha/bin/alpha", .data = "#!/bin/sh\necho alpha\n", .mode = 0o555 },
        .{ .path = "pkgs/alpha/README", .data = "alpha", .mode = 0o444 },
        .{ .path = "pkgs/beta/lib/beta.txt", .data = "beta", .mode = 0o444 },
        .{ .path = "manifest.txt", .data = "alpha\nbeta\n", .mode = 0o444 },
        .{ .path = "bin/list", .data = "#!/bin/sh\ncat manifest.txt\n", .mode = 0o555 },
    }) |e| {
        const got = try store.readFileAlloc(io, e.path, gpa, .limited(256));
        defer gpa.free(got);
        try testing.expectEqualStrings(e.data, got);
        if (Io.File.Permissions.has_executable_bit)
            try testing.expectEqual(e.mode, (try store.statFile(io, e.path, .{})).permissions.toMode() & 0o777);
    }
    if (Io.File.Permissions.has_executable_bit) {
        try testing.expectEqual(@as(u32, 0o555), (try store.statFile(io, "pkgs/alpha", .{})).permissions.toMode() & 0o777);
        try testing.expectEqual(@as(u32, 0o555), (try w.ws.store.statFile(io, w.spec.dest_rel, .{})).permissions.toMode() & 0o777);
    }

    try testing.expectEqual(@as(usize, 0), try reg.serve(0, &routes, .{ .w = &w }));
    externals.deleteTreeForce(io, w.ws.store, w.spec.dest_rel);
    try testing.expectEqual(@as(usize, 1), try reg.serve(1, &routes, .{ .w = &w }));
    const again = try w.ws.store.readFileAlloc(io, "toolchains/store/pkgs/beta/lib/beta.txt", gpa, .limited(64));
    defer gpa.free(again);
    try testing.expectEqualStrings("beta", again);
}

test "install refuses an archive hash the lock file does not pin, before downloading it" {
    const gpa = testing.allocator;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const lock = try reg.lock(&.{"alpha"}, "unpinned-hash");
    defer gpa.free(lock);
    var w = try Workspace.init(gpa, lock, store_fixture.wasm);
    defer w.deinit();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    const routes = [_]TestRegistry.Route{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/alpha.zip", .body = reg.alpha } };
    try testing.expectEqual(@as(usize, 1), try reg.serve(2, &routes, .{ .w = &w, .diag = &diag, .expect = error.HashNotInLockfile }));

    var flipped = std.fmt.bytesToHex(sha256Of(reg.alpha), .lower);
    std.mem.reverse(u8, &flipped);
    const expected = try std.fmt.allocPrint(gpa, "store \"pkgs\" (plugin \"fixture\"): the plugin returned archive {s}/alpha.zip with sha256 {s}, which the lock file does not pin; refusing to download it", .{ reg.base, &flipped });
    defer gpa.free(expected);
    try testing.expectEqualStrings(expected, diag.get().?);
    try testing.expect(!w.published());
}

test "install fails on a tampered archive, keeps it out of the CAS and publishes nothing" {
    const gpa = testing.allocator;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const lock = try reg.lock(&.{"alpha"}, "");
    defer gpa.free(lock);
    var w = try Workspace.init(gpa, lock, store_fixture.wasm);
    defer w.deinit();
    const tampered = try archive.buildArchive(gpa, .zip, &.{.{ .name = "alpha-1.0/bin/alpha", .data = "#!/bin/sh\nevil\n", .mode = 0o755 }});
    defer gpa.free(tampered);
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    const routes = [_]TestRegistry.Route{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/alpha.zip", .body = tampered } };
    try testing.expectEqual(@as(usize, 2), try reg.serve(2, &routes, .{ .w = &w, .diag = &diag, .expect = error.HashMismatch }));

    const expected = try std.fmt.allocPrint(gpa, "store \"pkgs\" (plugin \"fixture\"): {s}/alpha.zip does not match sha256 {s} from the lock file", .{ reg.base, &std.fmt.bytesToHex(sha256Of(reg.alpha), .lower) });
    defer gpa.free(expected);
    try testing.expectEqualStrings(expected, diag.get().?);
    try testing.expect(w.ws.cas.statHash(testing.io, sha256Of(tampered)) == null);
    try testing.expect(w.ws.cas.statHash(testing.io, sha256Of(reg.alpha)) == null);
    try testing.expect(!w.published());
}

test "install refuses a dest or file path that leaves the store" {
    const gpa = testing.allocator;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const Case = struct { mode: []const u8, msg: []const u8 };
    for ([_]Case{
        .{ .mode = "escape-dest", .msg = "/alpha.zip has dest \"../escape\", which is not a safe relative path" },
        .{ .mode = "escape-file", .msg = "store \"pkgs\" (plugin \"fixture\"): file \"pkgs/../manifest.txt\" is not a safe relative path" },
    }) |c| {
        const lock = try reg.lock(&.{"alpha"}, c.mode);
        defer gpa.free(lock);
        var w = try Workspace.init(gpa, lock, store_fixture.wasm);
        defer w.deinit();
        var diag = Diagnostic.init(gpa);
        defer diag.deinit();
        const routes = [_]TestRegistry.Route{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/alpha.zip", .body = reg.alpha } };
        try testing.expectEqual(@as(usize, 1), try reg.serve(2, &routes, .{ .w = &w, .diag = &diag, .expect = error.UnsafeStorePath }));
        try testing.expect(std.mem.endsWith(u8, diag.get().?, c.msg));
        try testing.expect(!w.published());
        try testing.expectError(error.FileNotFound, w.ws.store.statFile(testing.io, "toolchains/escape", .{}));
    }
}

test "install refuses a fifth fetch round, a round of more than 64 URLs and a non-http URL without fetching" {
    const gpa = testing.allocator;
    const Case = struct { mode: []const u8, err: anyerror, msg: []const u8 };
    for ([_]Case{
        .{ .mode = "endless", .err = error.TooManyFetchRounds, .msg = "store \"pkgs\" (plugin \"fixture\"): asked to fetch in round 4; at most 4 fetch rounds are allowed" },
        .{ .mode = "too-many-urls", .err = error.TooManyUrls, .msg = "store \"pkgs\" (plugin \"fixture\"): asked to fetch 65 URLs in round 0; at most 64 are allowed" },
        .{ .mode = "file-url", .err = error.PluginProtocol, .msg = "store \"pkgs\" (plugin \"fixture\"): asked to fetch file:///etc/passwd, which is not http or https" },
    }) |c| {
        const lock = try std.fmt.allocPrint(gpa, "base http://127.0.0.1:1\nmode {s}\n", .{c.mode});
        defer gpa.free(lock);
        var w = try Workspace.init(gpa, lock, store_fixture.wasm);
        defer w.deinit();
        var diag = Diagnostic.init(gpa);
        defer diag.deinit();
        try testing.expectError(c.err, w.installStore(&diag));
        try testing.expectEqualStrings(c.msg, diag.get().?);
        try testing.expect(!w.published());
    }
}

test "a plugin error, an HTTP error status it reports and a failed check round reach the diagnostic" {
    const gpa = testing.allocator;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const all = [_]TestRegistry.Route{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/alpha.zip", .body = reg.alpha } };
    const Case = struct { mode: []const u8, routes: []const TestRegistry.Route, requests: usize, err: anyerror, msg: []const u8 };
    for ([_]Case{
        .{ .mode = "error", .routes = &all, .requests = 0, .err = error.PluginFailed, .msg = "store \"pkgs\" (plugin \"fixture\"): registry is down" },
        .{ .mode = "", .routes = &.{}, .requests = 1, .err = error.PluginFailed, .msg = "store \"pkgs\" (plugin \"fixture\"): index.json returned HTTP 404" },
        .{ .mode = "check-fails", .routes = &all, .requests = 2, .err = error.StoreCheckFailed, .msg = "store \"pkgs\" (plugin \"fixture\"): check failed: unpacked tree does not match the lock" },
    }) |c| {
        const lock = try reg.lock(&.{"alpha"}, c.mode);
        defer gpa.free(lock);
        var w = try Workspace.init(gpa, lock, store_fixture.wasm);
        defer w.deinit();
        var diag = Diagnostic.init(gpa);
        defer diag.deinit();
        try testing.expectEqual(c.requests, try reg.serve(2, c.routes, .{ .w = &w, .diag = &diag, .expect = c.err }));
        try testing.expectEqualStrings(c.msg, diag.get().?);
        try testing.expect(!w.published());
    }
}

test "install refuses a module without the store capability, a module changed since keying and a non-UTF-8 lock file" {
    const gpa = testing.allocator;
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    {
        var w = try Workspace.init(gpa, "base http://127.0.0.1:1\n", sync_fixture.wasm);
        defer w.deinit();
        try testing.expectError(error.PluginCapabilityMissing, w.installStore(&diag));
        try testing.expectEqualStrings("plugin \"fixture\" has no `store` capability, which this Sindri needs at protocol 1", diag.get().?);
    }
    {
        var w = try Workspace.init(gpa, "base http://127.0.0.1:1\n", store_fixture.wasm);
        defer w.deinit();
        w.spec.module_sha256 = sha256Of(sync_fixture.wasm);
        try testing.expectError(error.PluginModuleChanged, w.installStore(&diag));
        try testing.expectEqualStrings("store \"pkgs\" (plugin \"fixture\"): the plugin module plugin.wasm changed during the build; run it again", diag.get().?);
    }
    {
        var w = try Workspace.init(gpa, "base \xff\n", store_fixture.wasm);
        defer w.deinit();
        try testing.expectError(error.LockfileNotUtf8, w.installStore(&diag));
        try testing.expectEqualStrings("store \"pkgs\" (plugin \"fixture\"): lock file registry.lock is not UTF-8 text", diag.get().?);
        try testing.expect(!w.published());
    }
}

test "checkPlan refuses unsafe, nested and clashing paths and too many file bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const who: Who = .{ .store = "s", .plugin = "p" };
    const sha = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const lock = "pinned " ++ sha ++ "\n";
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

    try checkPlan(a, who, .{ .archives = &.{ ar("a/b"), ar("a/c") }, .files = &.{ file("a/d"), file("e") } }, lock, null);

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
        .{ .plan = .{ .files = &.{file("c:x")} }, .err = error.UnsafeStorePath },
        .{ .plan = .{ .files = &.{file("a\x00b")} }, .err = error.UnsafeStorePath },
        .{ .plan = .{ .files = &.{file("..")} }, .err = error.UnsafeStorePath },
        .{ .plan = .{ .files = &.{file(externals.marker_name)} }, .err = error.UnsafeStorePath },
        .{ .plan = .{ .archives = &.{ ar("a"), ar("a") } }, .err = error.StorePathConflict },
        .{ .plan = .{ .archives = &.{ ar("a"), ar("a/b") } }, .err = error.StorePathConflict },
        .{ .plan = .{ .archives = &.{ ar("a/b/c"), ar("a/b") } }, .err = error.StorePathConflict },
        .{ .plan = .{ .archives = &.{ar("a")}, .files = &.{file("a")} }, .err = error.StorePathConflict },
        .{ .plan = .{ .archives = &.{ar("a")}, .files = &.{file("a/x")} }, .err = error.StorePathConflict },
        .{ .plan = .{ .archives = &.{ar("a/b")}, .files = &.{file("a")} }, .err = error.StorePathConflict },
        .{ .plan = .{ .files = &.{ file("x"), file("x") } }, .err = error.StorePathConflict },
        .{ .plan = .{ .files = &.{ file("x"), file("x/y") } }, .err = error.StorePathConflict },
        .{ .plan = .{ .archives = &.{.{ .url = "file:///etc/a.zip", .sha256 = sha, .format = .zip, .dest = "a" }} }, .err = error.PluginProtocol },
        .{ .plan = .{ .archives = &.{.{ .url = "https://x/a.zip", .sha256 = "0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef", .format = .zip, .dest = "a" }} }, .err = error.PluginProtocol },
    };
    for (cases) |c| try testing.expectError(c.err, checkPlan(a, who, c.plan, lock, null));

    const big = try a.alloc(u8, max_file_bytes_total + 1);
    @memset(big, 'x');
    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.StoreTooLarge, checkPlan(a, who, .{ .files = &.{.{ .path = "big", .contents = big }} }, lock, &diag));
    try testing.expectEqualStrings("store \"s\" (plugin \"p\"): the store's files hold 16777217 bytes; at most 16777216 are allowed", diag.get().?);
}

test "parseReply reads each reply kind and names what breaks the protocol" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const who: Who = .{ .store = "s", .plugin = "p" };

    const fetch = try parseReply(a, who, "{\"protocol\":1,\"fetch\":[\"https://a\",\"http://b\"]}", null);
    try testing.expectEqualStrings("http://b", fetch.fetch[1]);
    try testing.expectEqualStrings("down", (try parseReply(a, who, "{\"protocol\":1,\"error\":\"down\"}", null)).failed);
    try testing.expect((try parseReply(a, who, "{\"protocol\":1,\"ok\":true}", null)) == .ok);
    const store = (try parseReply(a, who,
        \\{"protocol":1,"store":{"archives":[{"url":"https://x/a.tgz","sha256":"aa","format":"tar_gz","strip_components":2,"dest":"a"}],
        \\ "files":[{"path":"f","contents":"c","executable":true}],"check":true}}
    , null)).store;
    try testing.expectEqual(archive.Format.tar_gz, store.archives[0].format);
    try testing.expectEqual(@as(u32, 2), store.archives[0].strip_components);
    try testing.expect(store.files[0].executable);
    try testing.expect(store.check);
    const bare = (try parseReply(a, who, "{\"protocol\":1,\"store\":{}}", null)).store;
    try testing.expectEqual(@as(usize, 0), bare.archives.len);
    try testing.expect(!bare.check);

    var diag = Diagnostic.init(testing.allocator);
    defer diag.deinit();
    for ([_][]const u8{
        "nope",
        "[]",
        "{\"protocol\":2,\"ok\":true}",
        "{\"protocol\":1}",
        "{\"protocol\":1,\"ok\":false}",
        "{\"protocol\":1,\"fetch\":[1]}",
        "{\"protocol\":1,\"store\":{\"archives\":[{\"url\":\"u\",\"sha256\":\"s\",\"format\":\"rar\",\"dest\":\"d\"}]}}",
        "{\"protocol\":1,\"store\":{\"archives\":[{\"url\":\"u\",\"sha256\":\"s\",\"format\":\"zip\",\"dest\":\"d\",\"strip_components\":17}]}}",
        "{\"protocol\":1,\"fetch\":[],\"store\":{}}",
        "{\"protocol\":1,\"ok\":true,\"error\":\"x\"}",
        "{\"protocol\":1,\"store\":{\"files\":[{\"path\":\"p\"}]}}",
    }) |json| try testing.expectError(error.PluginProtocol, parseReply(a, who, json, &diag));
    try testing.expectEqualStrings("store \"s\" (plugin \"p\"): broke store protocol 1: a file has no \"contents\"", diag.get().?);
}

test "store and check requests carry the lock file, the platform, the round and the responses or listing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req: Request = .{ .store = "tf", .lockfile_path = "infra/.terraform.lock.hcl", .lockfile = "provider \"x\" {}\n", .os = "linux", .arch = "aarch64" };
    try testing.expectEqualStrings(
        \\{"protocol":1,"request":"store","store":"tf","lockfile":{"path":"infra/.terraform.lock.hcl","contents":"provider \"x\" {}\n"},"platform":{"os":"linux","arch":"aarch64"},"round":0,"responses":[]}
    , try req.storeJson(a, 0, &.{}));
    try testing.expectEqualStrings(
        \\{"protocol":1,"request":"store","store":"tf","lockfile":{"path":"infra/.terraform.lock.hcl","contents":"provider \"x\" {}\n"},"platform":{"os":"linux","arch":"aarch64"},"round":1,"responses":[{"url":"https://r/i","status":404,"body":"gone"}]}
    , try req.storeJson(a, 1, &.{.{ .url = "https://r/i", .status = 404, .body = "gone" }}));
    try testing.expectEqualStrings(
        \\{"protocol":1,"request":"check","store":"tf","lockfile":{"path":"infra/.terraform.lock.hcl","contents":"provider \"x\" {}\n"},"platform":{"os":"linux","arch":"aarch64"},"round":2,"listing":[{"path":"a/b","sha256":"00","executable":true}]}
    , try req.checkJson(a, 2, &.{.{ .path = "a/b", .sha256 = "00", .executable = true }}));
}

test "listing covers every regular file, sorted bytewise, with its sha256 and executable bit, and skips symlinks" {
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "b/c");
    try tmp.dir.writeFile(io, .{ .sub_path = "b/c/d", .data = "d", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(io, .{ .sub_path = "b-x", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Z", .data = "" });
    try tmp.dir.symLink(io, "b-x", "link", .{});

    const list = try listStore(io, testing.allocator, arena.allocator(), tmp.dir);
    try testing.expectEqual(@as(usize, 3), list.len);
    try testing.expectEqualStrings("Z", list[0].path);
    try testing.expectEqualStrings("b-x", list[1].path);
    try testing.expectEqualStrings("b/c/d", list[2].path);
    try testing.expectEqualStrings(&std.fmt.bytesToHex(sha256Of("d"), .lower), list[2].sha256);
    try testing.expectEqual(Io.File.Permissions.has_executable_bit, list[2].executable);
    try testing.expect(!list[1].executable);
}
