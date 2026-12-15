const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const local_cas = @import("../cas/local_cas.zig");
const fetch_mod = @import("../cas/fetch.zig");
const digest_mod = @import("../cas/digest.zig");
const workspace_mod = @import("../loader/workspace.zig");
const path_mod = @import("../loader/path.zig");
const validate = @import("../loader/validate.zig");
const wasm_host = @import("../rule_host/wasm_host.zig");
const rule_cache = @import("../rule_host/rule_cache.zig");
const diagnostic = @import("../diagnostic/diagnostic.zig");
const archive = @import("archive.zig");
const externals = @import("externals.zig");
const package_store = @import("package_store.zig");
const plugin = @import("plugin.zig");

const Diagnostic = diagnostic.Diagnostic;
const Digest = digest_mod.Digest;
const Sha256 = std.crypto.hash.sha2.Sha256;

const plugin_store_protocol = @import("plugin_store_protocol.zig");

pub const protocol_version = plugin_store_protocol.protocol_version;
pub const entry = plugin.Capability.entryPoint(.store);
pub const max_fetch_rounds = plugin_store_protocol.max_fetch_rounds;
pub const max_urls_per_round = plugin_store_protocol.max_urls_per_round;
pub const max_body_bytes = plugin_store_protocol.max_body_bytes;
pub const max_archives = plugin_store_protocol.max_archives;
pub const max_files = plugin_store_protocol.max_files;
pub const max_file_bytes_total = plugin_store_protocol.max_file_bytes_total;
pub const max_strip_components = plugin_store_protocol.max_strip_components;
pub const StoreError = plugin_store_protocol.StoreError;
pub const Lockfile = plugin_store_protocol.Lockfile;
pub const Who = plugin_store_protocol.Who;
pub const Format = plugin_store_protocol.Format;
pub const Archive = plugin_store_protocol.Archive;
pub const File = plugin_store_protocol.File;
pub const Plan = plugin_store_protocol.Plan;
pub const Reply = plugin_store_protocol.Reply;
pub const Response = plugin_store_protocol.Response;
pub const ListingEntry = plugin_store_protocol.ListingEntry;
pub const LockfileText = plugin_store_protocol.LockfileText;
pub const Request = plugin_store_protocol.Request;
pub const parseReply = plugin_store_protocol.parseReply;
pub const isSafePath = plugin_store_protocol.isSafePath;
pub const parseIntegrity = plugin_store_protocol.parseIntegrity;
pub const checkPlan = plugin_store_protocol.checkPlan;

pub const InstallSpec = struct {
    label: []const u8,
    plugin: []const u8,
    module: workspace_mod.PluginModule,
    module_sha256: [32]u8,
    lockfiles: []const Lockfile,
    os: []const u8,
    arch: []const u8,
    dest_rel: []const u8,
    marker: []const u8,
};

fn loaderWho(w: Who) plugin.Who {
    return .{ .plugin = w.plugin, .store = w.store };
}

fn unpackedFormat(f: Format) ?archive.Format {
    return switch (f) {
        .file => null,
        inline else => |t| @field(archive.Format, @tagName(t)),
    };
}

fn checkedKey(ar: Archive) ?[32]u8 {
    const text = ar.checked orelse return null;
    return package_store.checkedPinKey(text, @tagName(ar.format), ar.url);
}

const HashJob = struct {
    path: []const u8,
    sha256: [32]u8 = undefined,
    executable: bool = false,
    err: ?anyerror = null,
};

pub fn listStore(io: Io, gpa: Allocator, a: Allocator, dir: Io.Dir) ![]const ListingEntry {
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    var jobs: std.ArrayList(HashJob) = .empty;
    defer jobs.deinit(gpa);
    while (try walker.next(io)) |e| {
        if (e.kind != .file) continue;
        try jobs.append(gpa, .{ .path = try a.dupe(u8, e.path) });
    }
    const ctx: HashStore = .{ .io = io, .dir = dir };
    try package_store.forEachParallel(HashJob, jobs.items, &ctx, HashStore.hashOne);
    for (jobs.items) |j| if (j.err) |err| return err;
    const out = try a.alloc(ListingEntry, jobs.items.len);
    for (jobs.items, out) |j, *o| {
        const path = @constCast(j.path);
        if (Io.Dir.path.sep != '/') std.mem.replaceScalar(u8, path, Io.Dir.path.sep, '/');
        o.* = .{
            .path = path,
            .sha256 = try a.dupe(u8, &std.fmt.bytesToHex(j.sha256, .lower)),
            .executable = j.executable,
        };
    }
    std.mem.sort(ListingEntry, out, {}, struct {
        fn lt(_: void, x: ListingEntry, y: ListingEntry) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.lt);
    return out;
}

const HashStore = struct {
    io: Io,
    dir: Io.Dir,

    fn hashOne(h: *const HashStore, job: *HashJob) !void {
        var file = try h.dir.openFile(h.io, job.path, .{});
        defer file.close(h.io);
        var sha = Sha256.init(.{});
        var chunk: [64 * 1024]u8 = undefined;
        var off: u64 = 0;
        while (true) {
            const n = try file.readPositional(h.io, &.{&chunk}, off);
            if (n == 0) break;
            sha.update(chunk[0..n]);
            off += n;
        }
        job.sha256 = sha.finalResult();
        job.executable = path_mod.isExecutableMode((try file.stat(h.io)).permissions);
    }
};

pub fn install(io: Io, gpa: Allocator, ws_root: []const u8, cas: *local_cas.LocalCas, spec: InstallSpec, diag: ?*Diagnostic) !void {
    var tree_read_only = true;
    const ctx: Fill = .{ .io = io, .gpa = gpa, .cas = cas, .spec = spec, .diag = diag, .tree_read_only = &tree_read_only };
    try package_store.install(io, gpa, ws_root, cas.store_path, .{
        .what = "store",
        .name = spec.label,
        .dest_rel = spec.dest_rel,
        .marker = spec.marker,
        .read_only = true,
        .tree_read_only = &tree_read_only,
    }, &ctx, Fill.run, diag);
}

const Fill = struct {
    io: Io,
    gpa: Allocator,
    cas: *local_cas.LocalCas,
    spec: InstallSpec,
    diag: ?*Diagnostic,
    tree_read_only: *bool,

    fn who(f: *const Fill) Who {
        return .{ .store = f.spec.label, .plugin = f.spec.plugin };
    }

    fn run(f: *const Fill, ws_dir: Io.Dir, store: Io.Dir) !void {
        var arena_state = std.heap.ArenaAllocator.init(f.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const spec = f.spec;
        const texts = try a.alloc(LockfileText, spec.lockfiles.len);
        const locks = try a.alloc([]const u8, spec.lockfiles.len);
        for (spec.lockfiles, texts, locks) |lf, *text, *lock| {
            lock.* = try package_store.readLockfile(f.io, a, ws_dir, "store", spec.label, lf.path, lf.sha256, f.diag);
            if (!std.unicode.utf8ValidateSlice(lock.*)) {
                f.who().report(f.diag, "lock file {s} is not UTF-8 text", .{lf.path});
                return error.LockfileNotUtf8;
            }
            text.* = .{ .path = lf.path, .contents = lock.* };
        }

        var host = try wasm_host.WasmHost.init(f.gpa);
        defer host.deinit();
        var engine = try rule_cache.RuleEngine.init(f.io, f.gpa, f.cas, &host);
        defer engine.deinit();
        const module = try f.loadModule(a, ws_dir, &engine);
        const caps = try plugin.query(a, &host, module, spec.plugin, f.diag);
        try plugin.require(caps, spec.plugin, .store, protocol_version, f.diag);

        const req: Request = .{ .lockfiles = texts, .os = spec.os, .arch = spec.arch };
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
                    for (urls) |u| if (!validate.isHttpUrl(u)) {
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
        try checkPlan(a, f.who(), plan, locks, f.diag);
        f.tree_read_only.* = plan.read_only;
        const unpacked = try f.unpack(a, plan.archives, store);
        for (plan.files) |file| {
            if (Io.Dir.path.dirname(file.path)) |parent| try store.createDirPath(f.io, parent);
            store.deleteFile(f.io, file.path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
            try store.writeFile(f.io, .{
                .sub_path = file.path,
                .data = file.contents,
                .flags = .{ .permissions = if (file.executable) .executable_file else .default_file },
            });
        }
        if (!plan.check) return;
        const list = try listStore(f.io, f.gpa, a, store);
        errdefer for (unpacked) |u| if (u.indexed) package_store.dropCheckedPin(f.io, f.cas.store_path, u.key);
        switch (try f.call(a, &host, module, try req.checkJson(a, round + 1, list))) {
            .ok => |verified| for (unpacked) |u| {
                for (verified) |v| {
                    if (std.mem.eql(u8, v, u.archive.dest)) break;
                } else {
                    f.who().report(f.diag, "check failed: the plugin did not verify archive {s} (dest \"{s}\")", .{ u.archive.url, u.archive.dest });
                    return error.StoreCheckFailed;
                }
            },
            .failed => |msg| {
                f.who().report(f.diag, "check failed: {s}", .{msg});
                return error.StoreCheckFailed;
            },
            else => return f.who().broke(f.diag, "replied to a check request with neither \"ok\" nor \"error\"", .{}),
        }
        for (unpacked) |u| if (!u.indexed) try package_store.indexCheckedPin(f.io, f.cas.store_path, u.key, u.blob);
    }

    fn call(f: *const Fill, a: Allocator, host: *wasm_host.WasmHost, module: *wasm_host.Module, request: []const u8) !Reply {
        var local = Diagnostic.init(f.gpa);
        defer local.deinit();
        const out = host.callEntry(a, module, entry, request, &local) catch |err| {
            f.who().report(f.diag, "{s} failed: {s}", .{ entry, local.get() orelse @errorName(err) });
            return switch (err) {
                error.GuestFailed, error.WasmTrap => error.PluginTrapped,
                else => err,
            };
        };
        return parseReply(a, f.who(), out, f.diag);
    }

    fn loadModule(f: *const Fill, a: Allocator, ws_dir: Io.Dir, engine: *rule_cache.RuleEngine) !*wasm_host.Module {
        const spec = f.spec;
        const source: plugin.ModuleSource = switch (spec.module) {
            .path => |path| .{ .path = .{ .path = path, .sha256 = spec.module_sha256 } },
            .http => |pin| .{ .http = pin },
            .label => return error.PluginModuleUnsupported,
        };
        return plugin.loadModule(f.io, a, ws_dir, f.cas, engine, loaderWho(f.who()), source, f.diag);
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
        fetcher.refuse_link_local = true;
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
        blob: ?Digest = null,
        indexed: bool = false,
        entry: archive.EntryReport = .{},
    };

    fn reportOverBudget(f: *const Fill, j: ArchiveJob, err: anyerror) void {
        const l = archive.unverified_limits;
        const at = if (err == error.ResponseTooLarge) "its download" else if (j.entry.name()) |name| name else "its header";
        f.who().report(f.diag, "archive {s} is pinned by \"checked\" and is unpacked before it is checked, so it may download and unpack at most {d} bytes in {d} entries with a zstd window of at most {d} bytes; it went over at {s} ({s})", .{ j.archive.url, l.max_bytes, l.max_entries, l.max_zstd_window_len, at, @errorName(err) });
    }

    const Checked = struct {
        archive: Archive,
        key: [32]u8,
        blob: Digest,
        indexed: bool,
    };

    const Unpack = struct { fill: *const Fill, store: Io.Dir };

    fn unpack(f: *const Fill, a: Allocator, archives: []const Archive, store: Io.Dir) ![]const Checked {
        const jobs = try f.gpa.alloc(ArchiveJob, archives.len);
        defer f.gpa.free(jobs);
        for (jobs, archives) |*j, ar| j.* = .{ .archive = ar };
        const ctx: Unpack = .{ .fill = f, .store = store };
        try package_store.forEachParallel(ArchiveJob, jobs, &ctx, unpackOne);
        for (jobs) |j| {
            const err = j.err orelse continue;
            if (err == error.HashMismatch)
                f.who().report(f.diag, "{s} does not match {s} {s} from the lock file", .{ j.archive.url, j.archive.pinName(), j.archive.pinText() })
            else if (err == error.ArchiveLinkRefused)
                f.who().report(f.diag, "archive {s} is pinned by \"checked\" but holds the link {s}; a checked archive may hold only regular files and directories", .{ j.archive.url, j.entry.name() orelse "?" })
            else if (j.archive.checked != null and (err == error.ArchiveTooLarge or err == error.ArchiveTooManyEntries or err == error.ArchiveWindowTooLarge or err == error.ResponseTooLarge))
                reportOverBudget(f, j, err)
            else
                f.who().report(f.diag, "failed to {s} {s} into {s}: {s}{f}", .{ j.step, j.archive.url, j.archive.dest, @errorName(err), j.failure });
            return err;
        }
        var checked: std.ArrayList(Checked) = .empty;
        for (jobs) |j| {
            const key = checkedKey(j.archive) orelse continue;
            try checked.append(a, .{ .archive = j.archive, .key = key, .blob = j.blob.?, .indexed = j.indexed });
        }
        return checked.items;
    }

    fn unpackOne(u: *const Unpack, job: *ArchiveJob) !void {
        const f = u.fill;
        const io = f.io;
        const ar = job.archive;
        var fetcher = fetch_mod.Fetcher.init(io, f.gpa, f.cas);
        fetcher.refuse_link_local = true;
        var file = if (checkedKey(ar)) |key| blk: {
            const got = try package_store.openCheckedOrFetch(&fetcher, ar.url, key, archive.unverified_limits.max_bytes, &job.step, &job.failure);
            job.blob = got.digest;
            job.indexed = got.indexed;
            break :blk got.file;
        } else try package_store.openPinned(&fetcher, ar.url, ar.pin() orelse return error.PluginProtocol, &job.step, &job.failure);
        defer file.close(io);
        errdefer if (job.indexed) package_store.dropCheckedPin(io, f.cas.store_path, checkedKey(ar).?);

        job.step = "unpack";
        const format = unpackedFormat(ar.format) orelse {
            job.step = "write";
            if (Io.Dir.path.dirname(ar.dest)) |parent| try u.store.createDirPath(io, parent);
            var out = try u.store.createFile(io, ar.dest, .{ .truncate = true, .permissions = .default_file });
            defer out.close(io);
            var chunk: [64 * 1024]u8 = undefined;
            var off: u64 = 0;
            while (true) {
                const n = try file.readPositional(io, &.{&chunk}, off);
                if (n == 0) break;
                try out.writePositionalAll(io, chunk[0..n], off);
                off += n;
            }
            return;
        };
        try u.store.createDirPath(io, ar.dest);
        var dest = try u.store.openDir(io, ar.dest, .{});
        defer dest.close(io);
        var read_buf: [64 * 1024]u8 = undefined;
        var reader = file.reader(io, &read_buf);
        try archive.extractWith(io, f.gpa, &reader, format, dest, &job.entry, .{ .strip_components = ar.strip_components, .normalize = ar.normalize, .refuse_links = ar.checked != null, .limits = if (ar.checked != null) archive.unverified_limits else .{} });
    }
};

const testing = std.testing;

const store_fixture = @import("store_fixture_plugin");
const sync_fixture = @import("sync_fixture_plugin");
const TestRegistry = package_store.TestRegistry;
const TestWorkspace = package_store.TestWorkspace;
const wat_fixture = @import("../rule_host/wat_fixture.zig");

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
    gamma: []u8,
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
        const gamma = try archive.buildArchive(gpa, .zip, &.{
            .{ .name = "gamma-3.0/package.json", .data = "old", .mode = 0o600 },
            .{ .name = "gamma-3.0/lib/link.js", .data = "../package.json", .kind = .symlink },
            .{ .name = "gamma-3.0/package.json", .data = "new", .mode = 0o640 },
        });
        errdefer gpa.free(gamma);
        const index = try std.fmt.allocPrint(gpa, "{{\"alpha\":\"{s}/alpha.zip\",\"beta\":\"{s}/beta.zip\",\"gamma\":\"{s}/gamma.zip\",\"delta\":\"{s}/delta.bin\"}}", .{ base, base, base, base });
        return .{ .gpa = gpa, .server = server, .base = base, .alpha = alpha, .beta = beta, .gamma = gamma, .index = index };
    }

    fn deinit(r: *Registry) void {
        r.server.deinit(testing.io);
        for ([_][]u8{ r.base, r.alpha, r.beta, r.gamma, r.index }) |b| r.gpa.free(b);
    }

    fn lock(r: *const Registry, pkgs: []const []const u8, mode: []const u8) ![]u8 {
        return r.lockWith(pkgs, .sha256, if (mode.len > 0) &.{mode} else &.{});
    }

    fn lockWith(r: *const Registry, pkgs: []const []const u8, pin: enum { sha256, sha512 }, modes: []const []const u8) ![]u8 {
        var out: Io.Writer.Allocating = .init(r.gpa);
        defer out.deinit();
        try out.writer.print("base {s}\n", .{r.base});
        for (pkgs) |p| {
            const bytes = if (std.mem.eql(u8, p, "alpha")) r.alpha else if (std.mem.eql(u8, p, "gamma")) r.gamma else r.beta;
            switch (pin) {
                .sha256 => try out.writer.print("pkg {s} {s}\n", .{ p, &std.fmt.bytesToHex(sha256Of(bytes), .lower) }),
                .sha512 => try out.writer.print("pkg {s} {s}\n", .{ p, &sriOf(bytes) }),
            }
        }
        for (modes) |m| try out.writer.print("mode {s}\n", .{m});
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
    locks: std.ArrayList(Lockfile) = .empty,

    fn init(gpa: Allocator, lock: []const u8, module: []const u8) !Workspace {
        var ws = try TestWorkspace.init(gpa, "registry.lock", lock);
        errdefer ws.deinit(gpa);
        try ws.tmp.dir.writeFile(testing.io, .{ .sub_path = "plugin.wasm", .data = module });
        return .{ .ws = ws, .spec = .{
            .label = "pkgs",
            .plugin = "fixture",
            .module = .{ .path = "plugin.wasm" },
            .module_sha256 = sha256Of(module),
            .lockfiles = &.{},
            .os = "linux",
            .arch = "x86_64",
            .dest_rel = "toolchains/store",
            .marker = "store-key",
        } };
    }

    fn deinit(w: *Workspace) void {
        w.locks.deinit(testing.allocator);
        w.ws.deinit(testing.allocator);
    }

    fn setLock(w: *Workspace, i: usize, path: []const u8, contents: []const u8) !void {
        try w.ws.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = contents });
        const lf: Lockfile = .{ .path = path, .sha256 = sha256Of(contents) };
        if (i < w.locks.items.len) w.locks.items[i] = lf else try w.locks.append(testing.allocator, lf);
    }

    fn installStore(w: *Workspace, diag: ?*Diagnostic) !void {
        if (w.locks.items.len == 0) {
            const lock = try w.ws.tmp.dir.readFileAlloc(testing.io, "registry.lock", testing.allocator, .limited(1 << 20));
            defer testing.allocator.free(lock);
            try w.setLock(0, "registry.lock", lock);
        }
        w.spec.lockfiles = w.locks.items;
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

test "install refuses a fetch round URL on a link-local address and names the URL, the address and the reason" {
    const gpa = testing.allocator;
    var w = try Workspace.init(gpa, "base http://169.254.169.254\n", store_fixture.wasm);
    defer w.deinit();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectError(error.LinkLocalAddress, w.installStore(&diag));
    try testing.expectEqualStrings("store \"pkgs\" (plugin \"fixture\"): failed to fetch http://169.254.169.254/index.json: LinkLocalAddress (refused to connect to 169.254.169.254:80: a store plugin's fetch may not reach a link-local address (169.254.0.0/16, fe80::/10), where cloud metadata services listen)", diag.get().?);
    try testing.expect(!w.published());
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
        try testing.expectEqualStrings("plugin \"fixture\" has no `store` capability, which this Sindri needs at protocol 4", diag.get().?);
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

test "install refuses a pinned plugin module whose download does not match, naming both hashes, and caches nothing" {
    const gpa = testing.allocator;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    var w = try Workspace.init(gpa, "base http://127.0.0.1:1\n", store_fixture.wasm);
    defer w.deinit();
    const module_url = try std.fmt.allocPrint(gpa, "{s}/plugin.wasm", .{reg.base});
    defer gpa.free(module_url);
    const pinned = std.fmt.bytesToHex(sha256Of("other bytes"), .lower);
    w.spec.module = .{ .http = .{ .url = module_url, .sha256 = &pinned } };
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    const routes = [_]TestRegistry.Route{.{ .path = "/plugin.wasm", .body = store_fixture.wasm }};
    try testing.expectEqual(@as(usize, 1), try reg.serve(1, &routes, .{ .w = &w, .diag = &diag, .expect = error.HashMismatch }));

    const expected = try std.fmt.allocPrint(gpa, "store \"pkgs\" (plugin \"fixture\"): {s} does not match its pinned sha256 (expected {s}, got {s}); the module was not used or cached", .{ module_url, &pinned, &std.fmt.bytesToHex(sha256Of(store_fixture.wasm), .lower) });
    defer gpa.free(expected);
    try testing.expectEqualStrings(expected, diag.get().?);
    try testing.expect(w.ws.cas.statHash(testing.io, sha256Of(store_fixture.wasm)) == null);
    try testing.expect(!w.published());
}

test "install fails naming a workspace plugin module it cannot read" {
    const gpa = testing.allocator;
    var w = try Workspace.init(gpa, "base http://127.0.0.1:1\n", store_fixture.wasm);
    defer w.deinit();
    try w.ws.tmp.dir.deleteFile(testing.io, "plugin.wasm");
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectError(error.PluginModuleMissing, w.installStore(&diag));
    try testing.expectEqualStrings("store \"pkgs\" (plugin \"fixture\"): cannot read plugin.wasm (FileNotFound)", diag.get().?);
    try testing.expect(!w.published());
}

fn sha512Of(bytes: []const u8) [64]u8 {
    var h: [64]u8 = undefined;
    std.crypto.hash.sha2.Sha512.hash(bytes, &h, .{});
    return h;
}

fn sriOf(bytes: []const u8) [7 + std.base64.standard.Encoder.calcSize(64)]u8 {
    var out: [7 + std.base64.standard.Encoder.calcSize(64)]u8 = undefined;
    @memcpy(out[0..7], "sha512-");
    _ = std.base64.standard.Encoder.encode(out[7..], &sha512Of(bytes));
    return out;
}

fn expectMode(dir: Io.Dir, path: []const u8, mode: u32) !void {
    if (!Io.File.Permissions.has_executable_bit) return;
    try testing.expectEqual(mode, (try dir.statFile(testing.io, path, .{})).permissions.toMode() & 0o777);
}

fn expectContents(dir: Io.Dir, path: []const u8, expected: []const u8) !void {
    const got = try dir.readFileAlloc(testing.io, path, testing.allocator, .limited(256));
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

test "install fetches an integrity-pinned archive, indexes its sha512 under cache/pins and reuses the CAS" {
    const gpa = testing.allocator;
    const io = testing.io;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const lock = try reg.lockWith(&.{"alpha"}, .sha512, &.{});
    defer gpa.free(lock);
    var w = try Workspace.init(gpa, lock, store_fixture.wasm);
    defer w.deinit();
    const routes = [_]TestRegistry.Route{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/alpha.zip", .body = reg.alpha } };
    try testing.expectEqual(@as(usize, 2), try reg.serve(2, &routes, .{ .w = &w }));

    try expectContents(w.ws.store, "toolchains/store/pkgs/alpha/README", "alpha");
    const index_rel = package_store.pinIndexPath("sha512", std.crypto.hash.sha2.Sha512, sha512Of(reg.alpha));
    var line_buf: [Digest.line_max_len]u8 = undefined;
    try expectContents(w.ws.store, &index_rel, Digest.fromBytes(reg.alpha).formatLine(&line_buf));

    externals.deleteTreeForce(io, w.ws.store, w.spec.dest_rel);
    try testing.expectEqual(@as(usize, 1), try reg.serve(1, &routes, .{ .w = &w }));
    try expectContents(w.ws.store, "toolchains/store/pkgs/alpha/README", "alpha");
}

test "install downloads an integrity-pinned archive again when its cached blob fails the sha512 check, and repairs the blob" {
    const gpa = testing.allocator;
    const io = testing.io;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const lock = try reg.lockWith(&.{"alpha"}, .sha512, &.{});
    defer gpa.free(lock);
    var w = try Workspace.init(gpa, lock, store_fixture.wasm);
    defer w.deinit();

    const digest = Digest.fromBytes(reg.alpha);
    const corrupt = try gpa.dupe(u8, reg.alpha);
    defer gpa.free(corrupt);
    corrupt[corrupt.len - 1] ^= 0xff;
    try w.ws.cas.blobs_dir.writeFile(io, .{ .sub_path = &digest.toHex(), .data = corrupt });
    const index_rel = package_store.pinIndexPath("sha512", std.crypto.hash.sha2.Sha512, sha512Of(reg.alpha));
    var line_buf: [Digest.line_max_len]u8 = undefined;
    try w.ws.store.createDirPath(io, Io.Dir.path.dirname(&index_rel).?);
    try w.ws.store.writeFile(io, .{ .sub_path = &index_rel, .data = digest.formatLine(&line_buf) });

    const routes = [_]TestRegistry.Route{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/alpha.zip", .body = reg.alpha } };
    try testing.expectEqual(@as(usize, 2), try reg.serve(2, &routes, .{ .w = &w }));
    try expectContents(w.ws.store, "toolchains/store/pkgs/alpha/README", "alpha");
    const repaired = try w.ws.cas.getBytes(io, gpa, digest);
    defer gpa.free(repaired);
    try testing.expectEqualSlices(u8, reg.alpha, repaired);
    try expectContents(w.ws.store, &index_rel, digest.formatLine(&line_buf));
}

test "install refuses an integrity the lock file does not pin and a download that does not match its integrity" {
    const gpa = testing.allocator;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const tampered = try archive.buildArchive(gpa, .zip, &.{.{ .name = "alpha-1.0/README", .data = "evil" }});
    defer gpa.free(tampered);
    const sri = sriOf(reg.alpha);
    const Case = struct { modes: []const []const u8, routes: []const TestRegistry.Route, requests: usize, err: anyerror, msg: []const u8 };
    var other = sri;
    other[7] = if (other[7] == 'A') 'B' else 'A';
    const unpinned = try std.fmt.allocPrint(gpa, "store \"pkgs\" (plugin \"fixture\"): the plugin returned archive {s}/alpha.zip with integrity {s}, which the lock file does not pin; refusing to download it", .{ reg.base, &other });
    defer gpa.free(unpinned);
    const mismatch = try std.fmt.allocPrint(gpa, "store \"pkgs\" (plugin \"fixture\"): {s}/alpha.zip does not match integrity {s} from the lock file", .{ reg.base, &sri });
    defer gpa.free(mismatch);
    for ([_]Case{
        .{ .modes = &.{"unpinned-hash"}, .routes = &.{.{ .path = "/index.json", .body = reg.index }}, .requests = 1, .err = error.HashNotInLockfile, .msg = unpinned },
        .{ .modes = &.{}, .routes = &.{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/alpha.zip", .body = tampered } }, .requests = 2, .err = error.HashMismatch, .msg = mismatch },
    }) |c| {
        const lock = try reg.lockWith(&.{"alpha"}, .sha512, c.modes);
        defer gpa.free(lock);
        var w = try Workspace.init(gpa, lock, store_fixture.wasm);
        defer w.deinit();
        var diag = Diagnostic.init(gpa);
        defer diag.deinit();
        try testing.expectEqual(c.requests, try reg.serve(c.requests, c.routes, .{ .w = &w, .diag = &diag, .expect = c.err }));
        try testing.expectEqualStrings(c.msg, diag.get().?);
        try testing.expect(w.ws.cas.statHash(testing.io, sha256Of(tampered)) == null);
        try testing.expect(!w.published());
    }
}

test "install keeps normalized modes and writable directories when the plan asks for read_only false, drops symlinks, lets a later duplicate win, and is ready on the next call" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const lock = try reg.lockWith(&.{ "alpha", "gamma" }, .sha256, &.{ "normalize", "writable" });
    defer gpa.free(lock);
    var w = try Workspace.init(gpa, lock, store_fixture.wasm);
    defer w.deinit();
    const routes = [_]TestRegistry.Route{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/alpha.zip", .body = reg.alpha }, .{ .path = "/gamma.zip", .body = reg.gamma } };
    try testing.expectEqual(@as(usize, 3), try reg.serve(3, &routes, .{ .w = &w }));

    var store = try w.ws.store.openDir(io, w.spec.dest_rel, .{});
    defer store.close(io);
    try expectMode(store, "pkgs/alpha/bin/alpha", 0o755);
    try expectMode(store, "pkgs/alpha/README", 0o644);
    try expectMode(store, "pkgs/alpha", 0o755);
    try expectMode(store, "pkgs/alpha/bin", 0o755);
    try expectMode(store, "manifest.txt", 0o644);
    try expectMode(store, "bin/list", 0o755);
    try expectContents(store, "pkgs/gamma/package.json", "new");
    try expectMode(store, "pkgs/gamma/package.json", 0o644);
    try testing.expectError(error.FileNotFound, store.statFile(io, "pkgs/gamma/lib/link.js", .{}));
    try testing.expectEqual(@as(usize, 0), try reg.serve(0, &routes, .{ .w = &w }));
    try expectMode(store, "pkgs/alpha/README", 0o644);
}

test "a plan's file replaces an unpacked file at the same path inside an archive dest" {
    const gpa = testing.allocator;
    const io = testing.io;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const lock = try reg.lockWith(&.{"alpha"}, .sha256, &.{"override"});
    defer gpa.free(lock);
    var w = try Workspace.init(gpa, lock, store_fixture.wasm);
    defer w.deinit();
    const routes = [_]TestRegistry.Route{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/alpha.zip", .body = reg.alpha } };
    try testing.expectEqual(@as(usize, 2), try reg.serve(2, &routes, .{ .w = &w }));

    var store = try w.ws.store.openDir(io, w.spec.dest_rel, .{});
    defer store.close(io);
    try expectContents(store, "pkgs/alpha/README", "overridden");
    try expectContents(store, "pkgs/alpha/bin/alpha", "#!/bin/sh\necho alpha\n");
    try expectMode(store, "pkgs/alpha/README", 0o444);
}

test "install refuses a plugin that offers store protocol 1, naming both protocol numbers" {
    const gpa = testing.allocator;
    const module = try wat_fixture.pluginReplyWasm(gpa, "{\"protocol\":1,\"capabilities\":{\"store\":1}}");
    defer gpa.free(module);
    var w = try Workspace.init(gpa, "base http://127.0.0.1:1\n", module);
    defer w.deinit();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectError(error.PluginCapabilityMissing, w.installStore(&diag));
    try testing.expectEqualStrings("plugin \"fixture\" offers `store` protocol 1, but this Sindri speaks store protocol 4; update the plugin", diag.get().?);
    try testing.expect(!w.published());
}

const delta_bytes = "delta: raw bytes, not an archive\n";

fn checkedIndexLine(w: *Workspace, url: []const u8, checked: []const u8, format: []const u8) ?[]u8 {
    const rel = package_store.checkedPinPath(package_store.checkedPinKey(checked, format, url));
    return w.ws.store.readFileAlloc(testing.io, &rel, testing.allocator, .limited(256)) catch null;
}

fn expectCheckedIndex(w: *Workspace, base: []const u8, file: []const u8, checked: []const u8, format: []const u8, bytes: ?[]const u8) !void {
    var url_buf: [256]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "{s}/{s}", .{ base, file });
    const got = checkedIndexLine(w, url, checked, format);
    defer if (got) |g| testing.allocator.free(g);
    const want = bytes orelse return testing.expect(got == null);
    var line_buf: [Digest.line_max_len]u8 = undefined;
    try testing.expectEqualStrings(Digest.fromBytes(want).formatLine(&line_buf), got orelse return error.TestExpectedIndexEntry);
}

test "install unpacks a checked archive, indexes it once the check verifies it, and reuses it from the index without the network under another key" {
    const gpa = testing.allocator;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const lock = try std.fmt.allocPrint(gpa, "base {s}\npkg alpha h1:alpha-sum checked\n", .{reg.base});
    defer gpa.free(lock);
    var w = try Workspace.init(gpa, lock, store_fixture.wasm);
    defer w.deinit();
    const routes = [_]TestRegistry.Route{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/alpha.zip", .body = reg.alpha } };
    try testing.expectEqual(@as(usize, 2), try reg.serve(2, &routes, .{ .w = &w }));
    try expectContents(w.ws.store, "toolchains/store/pkgs/alpha/README", "alpha");
    try expectCheckedIndex(&w, reg.base, "alpha.zip", "h1:alpha-sum", "zip", reg.alpha);
    try expectCheckedIndex(&w, reg.base, "alpha.zip", "h1:alpha-sum", "tar_gz", null);

    w.spec.dest_rel = "toolchains/other";
    w.spec.marker = "other-key";
    try testing.expectEqual(@as(usize, 1), try reg.serve(1, &routes, .{ .w = &w }));
    try expectContents(w.ws.store, "toolchains/other/pkgs/alpha/bin/alpha", "#!/bin/sh\necho alpha\n");
}

test "install refuses a checked pin no lock file holds and a checked archive without a check round, before downloading it" {
    const gpa = testing.allocator;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const Case = struct { mode: []const u8, err: anyerror, msg: []const u8 };
    const unpinned = try std.fmt.allocPrint(gpa, "store \"pkgs\" (plugin \"fixture\"): the plugin returned archive {s}/alpha.zip with checked mus-ahpla:1h, which the lock file does not pin; refusing to download it", .{reg.base});
    defer gpa.free(unpinned);
    const unchecked = try std.fmt.allocPrint(gpa, "store \"pkgs\" (plugin \"fixture\"): broke store protocol 4: archive {s}/alpha.zip is pinned by \"checked\", which needs \"check\": true", .{reg.base});
    defer gpa.free(unchecked);
    for ([_]Case{
        .{ .mode = "unpinned-hash", .err = error.HashNotInLockfile, .msg = unpinned },
        .{ .mode = "no-check", .err = error.PluginProtocol, .msg = unchecked },
    }) |c| {
        const lock = try std.fmt.allocPrint(gpa, "base {s}\npkg alpha h1:alpha-sum checked\nmode {s}\n", .{ reg.base, c.mode });
        defer gpa.free(lock);
        var w = try Workspace.init(gpa, lock, store_fixture.wasm);
        defer w.deinit();
        var diag = Diagnostic.init(gpa);
        defer diag.deinit();
        const routes = [_]TestRegistry.Route{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/alpha.zip", .body = reg.alpha } };
        try testing.expectEqual(@as(usize, 1), try reg.serve(2, &routes, .{ .w = &w, .diag = &diag, .expect = c.err }));
        try testing.expectEqualStrings(c.msg, diag.get().?);
        try testing.expect(!w.published());
        try testing.expect(w.ws.cas.statHash(testing.io, sha256Of(reg.alpha)) == null);
    }
}

test "a check that leaves a checked archive out of verified fails, publishes nothing and indexes nothing" {
    const gpa = testing.allocator;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const lock = try std.fmt.allocPrint(gpa, "base {s}\npkg alpha h1:alpha-sum checked\nmode unverified\n", .{reg.base});
    defer gpa.free(lock);
    var w = try Workspace.init(gpa, lock, store_fixture.wasm);
    defer w.deinit();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    const routes = [_]TestRegistry.Route{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/alpha.zip", .body = reg.alpha } };
    try testing.expectEqual(@as(usize, 2), try reg.serve(2, &routes, .{ .w = &w, .diag = &diag, .expect = error.StoreCheckFailed }));
    const expected = try std.fmt.allocPrint(gpa, "store \"pkgs\" (plugin \"fixture\"): check failed: the plugin did not verify archive {s}/alpha.zip (dest \"pkgs/alpha\")", .{reg.base});
    defer gpa.free(expected);
    try testing.expectEqualStrings(expected, diag.get().?);
    try testing.expect(!w.published());
    try expectCheckedIndex(&w, reg.base, "alpha.zip", "h1:alpha-sum", "zip", null);
}

test "a failed check drops the checked-pin index entries the install read, so the next install downloads the archive again" {
    const gpa = testing.allocator;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const lock = try std.fmt.allocPrint(gpa, "base {s}\npkg alpha h1:alpha-sum checked\n", .{reg.base});
    defer gpa.free(lock);
    const failing = try std.fmt.allocPrint(gpa, "{s}mode check-fails\n", .{lock});
    defer gpa.free(failing);
    var w = try Workspace.init(gpa, lock, store_fixture.wasm);
    defer w.deinit();
    const routes = [_]TestRegistry.Route{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/alpha.zip", .body = reg.alpha } };
    try testing.expectEqual(@as(usize, 2), try reg.serve(2, &routes, .{ .w = &w }));
    try expectCheckedIndex(&w, reg.base, "alpha.zip", "h1:alpha-sum", "zip", reg.alpha);

    try w.setLock(0, "registry.lock", failing);
    w.spec.dest_rel = "toolchains/failing";
    w.spec.marker = "failing-key";
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectEqual(@as(usize, 1), try reg.serve(1, &routes, .{ .w = &w, .diag = &diag, .expect = error.StoreCheckFailed }));
    try testing.expectEqualStrings("store \"pkgs\" (plugin \"fixture\"): check failed: unpacked tree does not match the lock", diag.get().?);
    try testing.expect(!w.published());
    try expectCheckedIndex(&w, reg.base, "alpha.zip", "h1:alpha-sum", "zip", null);

    try w.setLock(0, "registry.lock", lock);
    w.spec.dest_rel = "toolchains/again";
    w.spec.marker = "again-key";
    try testing.expectEqual(@as(usize, 2), try reg.serve(2, &routes, .{ .w = &w }));
    try expectCheckedIndex(&w, reg.base, "alpha.zip", "h1:alpha-sum", "zip", reg.alpha);
}

test "a checked archive that holds a symlink fails before the check round, naming the URL and the entry, and publishes and indexes nothing" {
    const gpa = testing.allocator;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const linked = try archive.buildArchive(gpa, .zip, &.{
        .{ .name = "alpha-1.0/a.go", .data = "package alpha" },
        .{ .name = "alpha-1.0/injected.go", .data = "a.go", .kind = .symlink },
    });
    defer gpa.free(linked);
    const lock = try std.fmt.allocPrint(gpa, "base {s}\npkg alpha h1:alpha-sum checked\n", .{reg.base});
    defer gpa.free(lock);
    var w = try Workspace.init(gpa, lock, store_fixture.wasm);
    defer w.deinit();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    const routes = [_]TestRegistry.Route{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/alpha.zip", .body = linked } };
    try testing.expectEqual(@as(usize, 2), try reg.serve(2, &routes, .{ .w = &w, .diag = &diag, .expect = error.ArchiveLinkRefused }));
    const expected = try std.fmt.allocPrint(gpa, "store \"pkgs\" (plugin \"fixture\"): archive {s}/alpha.zip is pinned by \"checked\" but holds the link alpha-1.0/injected.go; a checked archive may hold only regular files and directories", .{reg.base});
    defer gpa.free(expected);
    try testing.expectEqualStrings(expected, diag.get().?);
    try testing.expect(!w.published());
    try expectCheckedIndex(&w, reg.base, "alpha.zip", "h1:alpha-sum", "zip", null);
}

test "a checked archive whose entries declare more bytes than the unverified budget fails before writing them, naming the URL and the entry, and publishes and indexes nothing" {
    const gpa = testing.allocator;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const bomb = try archive.buildArchive(gpa, .zip, &.{.{ .name = "alpha-1.0/a.go", .data = "package alpha" }});
    defer gpa.free(bomb);
    const declared: u32 = @intCast(archive.unverified_limits.max_bytes + 1);
    const local = std.mem.find(u8, bomb, &std.zip.local_file_header_sig).?;
    std.mem.writeInt(u32, bomb[local + 22 ..][0..4], declared, .little);
    const central = std.mem.find(u8, bomb, &std.zip.central_file_header_sig).?;
    std.mem.writeInt(u32, bomb[central + 24 ..][0..4], declared, .little);
    const lock = try std.fmt.allocPrint(gpa, "base {s}\npkg alpha h1:alpha-sum checked\n", .{reg.base});
    defer gpa.free(lock);
    var w = try Workspace.init(gpa, lock, store_fixture.wasm);
    defer w.deinit();
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    const routes = [_]TestRegistry.Route{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/alpha.zip", .body = bomb } };
    try testing.expectEqual(@as(usize, 2), try reg.serve(2, &routes, .{ .w = &w, .diag = &diag, .expect = error.ArchiveTooLarge }));
    const expected = try std.fmt.allocPrint(gpa, "store \"pkgs\" (plugin \"fixture\"): archive {s}/alpha.zip is pinned by \"checked\" and is unpacked before it is checked, so it may download and unpack at most 524288000 bytes in 262144 entries with a zstd window of at most 134217728 bytes; it went over at alpha-1.0/a.go (ArchiveTooLarge)", .{reg.base});
    defer gpa.free(expected);
    try testing.expectEqualStrings(expected, diag.get().?);
    try testing.expect(!w.published());
    try expectCheckedIndex(&w, reg.base, "alpha.zip", "h1:alpha-sum", "zip", null);
}

test "an indexed checked blob that fails to unpack has its index entry dropped, so the next install downloads the archive" {
    const gpa = testing.allocator;
    const io = testing.io;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const lock = try std.fmt.allocPrint(gpa, "base {s}\npkg alpha h1:alpha-sum checked\n", .{reg.base});
    defer gpa.free(lock);
    var w = try Workspace.init(gpa, lock, store_fixture.wasm);
    defer w.deinit();
    const junk = "not a zip archive";
    const blob = try w.ws.cas.putBytes(io, junk);
    const url = try std.fmt.allocPrint(gpa, "{s}/alpha.zip", .{reg.base});
    defer gpa.free(url);
    try package_store.indexCheckedPin(io, w.ws.cas.store_path, package_store.checkedPinKey("h1:alpha-sum", "zip", url), blob);
    try expectCheckedIndex(&w, reg.base, "alpha.zip", "h1:alpha-sum", "zip", junk);

    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    const routes = [_]TestRegistry.Route{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/alpha.zip", .body = reg.alpha } };
    var index_only: TestRegistry = .{ .server = reg.server, .io = io, .requests = 1, .routes = &routes };
    const t = try std.Thread.spawn(.{}, TestRegistry.run, .{&index_only});
    const result = w.installStore(&diag);
    t.join();
    try testing.expect(std.meta.isError(result));
    try testing.expect(std.mem.find(u8, diag.get().?, "failed to unpack") != null);
    try testing.expect(!w.published());
    try expectCheckedIndex(&w, reg.base, "alpha.zip", "h1:alpha-sum", "zip", null);

    try testing.expectEqual(@as(usize, 2), try reg.serve(2, &routes, .{ .w = &w }));
    try expectContents(w.ws.store, "toolchains/store/pkgs/alpha/README", "alpha");
    try expectCheckedIndex(&w, reg.base, "alpha.zip", "h1:alpha-sum", "zip", reg.alpha);
}

test "a checked blob indexed for another URL with the same pin and format is not reused; the archive is downloaded from its own URL" {
    const gpa = testing.allocator;
    const io = testing.io;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const lock = try std.fmt.allocPrint(gpa, "base {s}\npkg alpha h1:alpha-sum checked\n", .{reg.base});
    defer gpa.free(lock);
    var w = try Workspace.init(gpa, lock, store_fixture.wasm);
    defer w.deinit();
    const other = "https://elsewhere.invalid/alpha.zip";
    const blob = try w.ws.cas.putBytes(io, reg.beta);
    try package_store.indexCheckedPin(io, w.ws.cas.store_path, package_store.checkedPinKey("h1:alpha-sum", "zip", other), blob);

    const routes = [_]TestRegistry.Route{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/alpha.zip", .body = reg.alpha } };
    try testing.expectEqual(@as(usize, 2), try reg.serve(2, &routes, .{ .w = &w }));
    try expectContents(w.ws.store, "toolchains/store/pkgs/alpha/README", "alpha");
    try expectCheckedIndex(&w, reg.base, "alpha.zip", "h1:alpha-sum", "zip", reg.alpha);
    try expectCheckedIndex(&w, "https://elsewhere.invalid", "alpha.zip", "h1:alpha-sum", "zip", reg.beta);
}

test "a file-format archive is written verbatim to its dest, read-only, and listed in the check round" {
    const gpa = testing.allocator;
    const io = testing.io;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const lock = try std.fmt.allocPrint(gpa, "base {s}\npkg alpha {s}\npkg delta {s} file\npkg gamma h1:gamma-mod checked_file\n", .{ reg.base, &std.fmt.bytesToHex(sha256Of(reg.alpha), .lower), &std.fmt.bytesToHex(sha256Of(delta_bytes), .lower) });
    defer gpa.free(lock);
    var w = try Workspace.init(gpa, lock, store_fixture.wasm);
    defer w.deinit();
    const routes = [_]TestRegistry.Route{
        .{ .path = "/index.json", .body = reg.index },
        .{ .path = "/alpha.zip", .body = reg.alpha },
        .{ .path = "/delta.bin", .body = delta_bytes },
        .{ .path = "/gamma.zip", .body = reg.gamma },
    };
    try testing.expectEqual(@as(usize, 4), try reg.serve(4, &routes, .{ .w = &w }));
    var store = try w.ws.store.openDir(io, w.spec.dest_rel, .{});
    defer store.close(io);
    try expectContents(store, "files/delta", delta_bytes);
    try expectMode(store, "files/delta", 0o444);
    const gamma = try store.readFileAlloc(io, "files/gamma", gpa, .limited(4096));
    defer gpa.free(gamma);
    try testing.expectEqualSlices(u8, reg.gamma, gamma);
    try expectContents(store, "pkgs/alpha/README", "alpha");
    try expectCheckedIndex(&w, reg.base, "gamma.zip", "h1:gamma-mod", "file", reg.gamma);
    try expectCheckedIndex(&w, reg.base, "gamma.zip", "h1:gamma-mod", "zip", null);
}

test "install refuses a file inside a file archive's dest, and strip_components or normalize on a file archive" {
    const gpa = testing.allocator;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const Case = struct { mode: []const u8, err: anyerror, msg: []const u8 };
    const broke = try std.fmt.allocPrint(gpa, "store \"pkgs\" (plugin \"fixture\"): broke store protocol 4: archive {s}/delta.bin has format \"file\", which needs strip_components 0 and normalize false", .{reg.base});
    defer gpa.free(broke);
    for ([_]Case{
        .{ .mode = "file-inside", .err = error.StorePathConflict, .msg = "store \"pkgs\" (plugin \"fixture\"): \"files/delta/x\" lies inside archive dest \"files/delta\"" },
        .{ .mode = "file-strip", .err = error.PluginProtocol, .msg = broke },
        .{ .mode = "file-normalize", .err = error.PluginProtocol, .msg = broke },
    }) |c| {
        const lock = try std.fmt.allocPrint(gpa, "base {s}\npkg delta {s} file\nmode {s}\n", .{ reg.base, &std.fmt.bytesToHex(sha256Of(delta_bytes), .lower), c.mode });
        defer gpa.free(lock);
        var w = try Workspace.init(gpa, lock, store_fixture.wasm);
        defer w.deinit();
        var diag = Diagnostic.init(gpa);
        defer diag.deinit();
        const routes = [_]TestRegistry.Route{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/delta.bin", .body = delta_bytes } };
        try testing.expectEqual(@as(usize, 1), try reg.serve(2, &routes, .{ .w = &w, .diag = &diag, .expect = c.err }));
        try testing.expectEqualStrings(c.msg, diag.get().?);
        try testing.expect(!w.published());
    }
}

test "install sends every lock file in declaration order, accepts a pin only the second one holds, and names a second lock file that is not UTF-8 or changed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var reg = try Registry.init(gpa);
    defer reg.deinit();
    const first = try std.fmt.allocPrint(gpa, "base {s}\nmode list-lockfiles\n", .{reg.base});
    defer gpa.free(first);
    const second = try std.fmt.allocPrint(gpa, "pkg alpha {s}\n", .{&std.fmt.bytesToHex(sha256Of(reg.alpha), .lower)});
    defer gpa.free(second);
    {
        var w = try Workspace.init(gpa, first, store_fixture.wasm);
        defer w.deinit();
        try w.setLock(0, "registry.lock", first);
        try w.setLock(1, "second.lock", second);
        const routes = [_]TestRegistry.Route{ .{ .path = "/index.json", .body = reg.index }, .{ .path = "/alpha.zip", .body = reg.alpha } };
        try testing.expectEqual(@as(usize, 2), try reg.serve(2, &routes, .{ .w = &w }));
        try expectContents(w.ws.store, "toolchains/store/lockfiles.txt", "registry.lock\nsecond.lock\n");
        try expectContents(w.ws.store, "toolchains/store/pkgs/alpha/README", "alpha");
    }
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    {
        var w = try Workspace.init(gpa, first, store_fixture.wasm);
        defer w.deinit();
        try w.setLock(0, "registry.lock", first);
        try w.setLock(1, "second.lock", "pkg \xff\n");
        try testing.expectError(error.LockfileNotUtf8, w.installStore(&diag));
        try testing.expectEqualStrings("store \"pkgs\" (plugin \"fixture\"): lock file second.lock is not UTF-8 text", diag.get().?);
        try testing.expect(!w.published());
    }
    {
        var w = try Workspace.init(gpa, first, store_fixture.wasm);
        defer w.deinit();
        try w.setLock(0, "registry.lock", first);
        try w.setLock(1, "second.lock", second);
        try w.ws.tmp.dir.writeFile(io, .{ .sub_path = "second.lock", .data = "edited\n" });
        try testing.expectError(error.LockfileChanged, w.installStore(&diag));
        try testing.expectEqualStrings("store 'pkgs': second.lock changed during the build; run it again", diag.get().?);
        try testing.expect(!w.published());
    }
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
