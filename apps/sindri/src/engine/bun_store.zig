const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const local_cas = @import("../cas/local_cas.zig");
const fetch_mod = @import("../cas/fetch.zig");
const digest_mod = @import("../cas/digest.zig");
const diagnostic = @import("diagnostic.zig");
const archive = @import("archive.zig");
const externals = @import("externals.zig");
const bun_lock = @import("bun_lock.zig");
const package_store = @import("package_store.zig");

const Diagnostic = diagnostic.Diagnostic;
const Digest = digest_mod.Digest;
const Sha512 = std.crypto.hash.sha2.Sha512;

pub const index_dir = "cache/bun-packages";
pub const layout_version = "1";

pub const InstallSpec = struct {
    name: []const u8,
    lockfile: []const u8,
    lockfile_sha256: [32]u8,
    registry: []const u8,
    os: []const u8,
    cpu: []const u8,
    dest_rel: []const u8,
    marker: []const u8,
};

pub fn install(io: Io, gpa: Allocator, ws_root: []const u8, cas: *local_cas.LocalCas, spec: InstallSpec, diag: ?*Diagnostic) !void {
    const ctx: Fill = .{ .io = io, .gpa = gpa, .cas = cas, .spec = spec, .diag = diag };
    try package_store.install(io, gpa, ws_root, cas.store_path, .{ .what = "bun_packages", .name = spec.name, .dest_rel = spec.dest_rel, .marker = spec.marker }, &ctx, Fill.run, diag);
}

const Fill = struct {
    io: Io,
    gpa: Allocator,
    cas: *local_cas.LocalCas,
    spec: InstallSpec,
    diag: ?*Diagnostic,

    fn run(f: *const Fill, ws_dir: Io.Dir, store: Io.Dir) !void {
        const io = f.io;
        const gpa = f.gpa;
        const spec = f.spec;
        const lock_bytes = try package_store.readLockfile(io, gpa, ws_dir, "bun_packages", spec.name, spec.lockfile, spec.lockfile_sha256, f.diag);
        defer gpa.free(lock_bytes);
        var parse_diag = Diagnostic.init(gpa);
        defer parse_diag.deinit();
        var lock = bun_lock.parse(gpa, lock_bytes, spec.registry, &parse_diag) catch |err| {
            diagnostic.report(f.diag, "bun_packages '{s}': {s}: {s}", .{ spec.name, spec.lockfile, parse_diag.get() orelse @errorName(err) });
            return err;
        };
        defer lock.deinit();

        var jobs: std.ArrayList(Job) = .empty;
        defer jobs.deinit(gpa);
        for (lock.packages) |p| {
            if (bun_lock.matchesPlatform(p, spec.os, spec.cpu)) try jobs.append(gpa, .{ .pkg = p });
        }
        var store_root = try Io.Dir.openDirAbsolute(io, f.cas.store_path, .{});
        defer store_root.close(io);
        try store_root.createDirPath(io, index_dir);
        const shared: Shared = .{ .io = io, .gpa = gpa, .store_root = store_root, .store = store, .cas = f.cas };
        try package_store.forEachParallel(Job, jobs.items, &shared, installPackage);

        for (jobs.items) |j| {
            const err = j.err orelse continue;
            if (err == error.HashMismatch)
                diagnostic.report(f.diag, "bun_packages '{s}': {s}@{s} from {s} does not match its bun.lock integrity", .{ spec.name, j.pkg.name, j.pkg.version, j.pkg.url })
            else
                diagnostic.report(f.diag, "bun_packages '{s}': failed to {s} {s}@{s} ({s}, from {s}): {s}{f}", .{ spec.name, j.step, j.pkg.name, j.pkg.version, j.pkg.cache_folder, j.pkg.url, @errorName(err), j.failure });
            return err;
        }
    }
};

const Job = struct {
    pkg: bun_lock.Package,
    err: ?anyerror = null,
    failure: fetch_mod.Failure = .{},
    step: []const u8 = "",
};

const Shared = struct {
    io: Io,
    gpa: Allocator,
    store_root: Io.Dir,
    store: Io.Dir,
    cas: *local_cas.LocalCas,
};

fn installPackage(s: *const Shared, job: *Job) !void {
    const pkg = job.pkg;
    const integrity_hex = std.fmt.bytesToHex(pkg.integrity, .lower);
    var index_buf: [index_dir.len + 1 + integrity_hex.len]u8 = undefined;
    const index_rel = try std.fmt.bufPrint(&index_buf, index_dir ++ "/{s}", .{&integrity_hex});

    job.step = "fetch";
    var file = if (lookupIndex(s, index_rel)) |blob| cached: {
        job.step = "verify";
        break :cached try package_store.openVerified(s.io, s.cas, blob, Sha512, pkg.integrity) orelse retry: {
            s.store_root.deleteFile(s.io, index_rel) catch {};
            break :retry try fetchVerified(s, pkg, index_rel, &job.failure);
        };
    } else try fetchVerified(s, pkg, index_rel, &job.failure);
    defer file.close(s.io);

    job.step = "unpack";
    const folder = pkg.cache_folder;
    try s.store.createDirPath(s.io, folder);
    var dest = try s.store.openDir(s.io, folder, .{});
    defer dest.close(s.io);
    var read_buf: [64 * 1024]u8 = undefined;
    var reader = file.reader(s.io, &read_buf);
    try archive.extractWith(s.io, s.gpa, &reader, .tar_gz, dest, null, .{ .strip_components = 1, .npm = true });
}

fn lookupIndex(s: *const Shared, index_rel: []const u8) ?Digest {
    var buf: [128]u8 = undefined;
    const line = s.store_root.readFile(s.io, index_rel, &buf) catch return null;
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    const sp = std.mem.findScalar(u8, trimmed, ' ') orelse return null;
    const hash = Digest.parseHexHash(trimmed[0..sp]) catch return null;
    const size = std.fmt.parseInt(u64, trimmed[sp + 1 ..], 10) catch return null;
    return .{ .hash = hash, .size_bytes = size };
}

fn fetchVerified(s: *const Shared, pkg: bun_lock.Package, index_rel: []const u8, failure: *fetch_mod.Failure) !Io.File {
    var fetcher = fetch_mod.Fetcher.init(s.io, s.gpa, s.cas);
    var attempt: usize = 1;
    const pinned = while (true) : (attempt += 1) {
        if (fetcher.fetchSha512(pkg.url, pkg.integrity)) |p| break p else |err| switch (err) {
            error.HashMismatch, error.OutOfMemory => return err,
            else => if (attempt == package_store.fetch_attempts) {
                failure.* = fetcher.last_failure;
                failure.attempts = attempt;
                return err;
            },
        }
    };
    errdefer pinned.file.close(s.io);
    const d = pinned.digest;
    var line_buf: [96]u8 = undefined;
    const line = try std.fmt.bufPrint(&line_buf, "{s} {d}\n", .{ &d.toHex(), d.size_bytes });
    var tmp_buf: [64]u8 = undefined;
    const tmp_rel = try std.fmt.allocPrint(s.gpa, index_dir ++ "/{s}", .{local_cas.LocalCas.nextTempName(".tmp", &tmp_buf)});
    defer s.gpa.free(tmp_rel);
    try s.store_root.writeFile(s.io, .{ .sub_path = tmp_rel, .data = line });
    Io.Dir.rename(s.store_root, tmp_rel, s.store_root, index_rel, s.io) catch |err| {
        s.store_root.deleteFile(s.io, tmp_rel) catch {};
        return err;
    };
    return pinned.file;
}

const testing = std.testing;

const TestRegistry = package_store.TestRegistry;

fn sri(gpa: Allocator, bytes: []const u8) ![]u8 {
    var h: [64]u8 = undefined;
    Sha512.hash(bytes, &h, .{});
    var b64: [std.base64.standard.Encoder.calcSize(64)]u8 = undefined;
    return std.fmt.allocPrint(gpa, "sha512-{s}", .{std.base64.standard.Encoder.encode(&b64, &h)});
}

const TestWorkspace = package_store.TestWorkspace;

fn testSpec(lockfile: []const u8, registry: []const u8) InstallSpec {
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(lockfile, &h, .{});
    return .{
        .name = "bun_packages",
        .lockfile = "bun.lock",
        .lockfile_sha256 = h,
        .registry = registry,
        .os = "darwin",
        .cpu = "arm64",
        .dest_rel = "toolchains/store",
        .marker = "store-key",
    };
}

test "install lays out the platform's packages under Bun's cache folder names and reuses the CAS" {
    const gpa = testing.allocator;
    const io = testing.io;
    const a_tgz = try archive.buildArchive(gpa, .tar_gz, &.{
        .{ .name = "package/package.json", .data = "{\"name\":\"a\"}", .mode = 0o600 },
        .{ .name = "package/bin/a", .data = "#!/bin/sh", .mode = 0o755 },
    });
    defer gpa.free(a_tgz);
    const b_tgz = try archive.buildArchive(gpa, .tar_gz, &.{.{ .name = "b/index.js", .data = "b" }});
    defer gpa.free(b_tgz);
    const c_tgz = try archive.buildArchive(gpa, .tar_gz, &.{.{ .name = "package/c.node", .data = "c" }});
    defer gpa.free(c_tgz);
    const a_sri = try sri(gpa, a_tgz);
    defer gpa.free(a_sri);
    const b_sri = try sri(gpa, b_tgz);
    defer gpa.free(b_sri);
    const c_sri = try sri(gpa, c_tgz);
    defer gpa.free(c_sri);

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const registry = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/", .{server.socket.address.getPort()});
    defer gpa.free(registry);
    const lockfile = try std.fmt.allocPrint(gpa,
        \\{{
        \\  "lockfileVersion": 1,
        \\  "workspaces": {{ "": {{ "name": "t", }}, }},
        \\  "packages": {{
        \\    "a": ["a@1.0.0", "", {{}}, "{s}"],
        \\    "@s/b": ["@s/b@2.0.0-beta.1", "", {{}}, "{s}"],
        \\    "c-linux": ["c-linux@1.0.0", "", {{ "os": "linux", }}, "{s}"],
        \\  }},
        \\}}
    , .{ a_sri, b_sri, c_sri });
    defer gpa.free(lockfile);

    var ws = try TestWorkspace.init(gpa, "bun.lock", lockfile);
    defer ws.deinit(gpa);
    const spec = testSpec(lockfile, registry);

    var reg: TestRegistry = .{ .server = server, .io = io, .requests = 2, .routes = &.{
        .{ .path = "/a/-/a-1.0.0.tgz", .body = a_tgz },
        .{ .path = "/@s/b/-/b-2.0.0-beta.1.tgz", .body = b_tgz },
    } };
    {
        const t = try std.Thread.spawn(.{}, TestRegistry.run, .{&reg});
        defer t.join();
        try install(io, gpa, ws.root, &ws.cas, spec, null);
    }
    try testing.expectEqual(@as(usize, 2), reg.served.load(.monotonic));

    var store = try ws.store.openDir(io, spec.dest_rel, .{});
    defer store.close(io);
    const pkg = try store.readFileAlloc(io, "a@1.0.0@@@1/package.json", gpa, .limited(64));
    defer gpa.free(pkg);
    try testing.expectEqualStrings("{\"name\":\"a\"}", pkg);
    var name_buf: [128]u8 = undefined;
    const b_folder = try bun_lock.cacheFolderName(&name_buf, "@s/b", "2.0.0-beta.1");
    try testing.expect(std.mem.startsWith(u8, b_folder, "@s/b@2.0.0-"));
    var b_path_buf: [160]u8 = undefined;
    const b_index = try store.readFileAlloc(io, try std.fmt.bufPrint(&b_path_buf, "{s}/index.js", .{b_folder}), gpa, .limited(64));
    defer gpa.free(b_index);
    try testing.expectEqualStrings("b", b_index);
    try testing.expectError(error.FileNotFound, store.statFile(io, "c-linux@1.0.0@@@1", .{}));
    if (Io.File.Permissions.has_executable_bit) {
        try testing.expectEqual(@as(u32, 0o644), (try store.statFile(io, "a@1.0.0@@@1/package.json", .{})).permissions.toMode() & 0o777);
        try testing.expectEqual(@as(u32, 0o755), (try store.statFile(io, "a@1.0.0@@@1/bin/a", .{})).permissions.toMode() & 0o777);
    }

    try install(io, gpa, ws.root, &ws.cas, spec, null);
    externals.deleteTreeForce(io, ws.store, spec.dest_rel);
    try install(io, gpa, ws.root, &ws.cas, spec, null);
    try testing.expectEqual(@as(usize, 2), reg.served.load(.monotonic));
    const again = try ws.tmp.dir.readFileAlloc(io, ".sindri/toolchains/store/a@1.0.0@@@1/package.json", gpa, .limited(64));
    defer gpa.free(again);
    try testing.expectEqualStrings(pkg, again);
}

test "install refuses a tarball that does not match its bun.lock integrity" {
    const gpa = testing.allocator;
    const io = testing.io;
    const real = try archive.buildArchive(gpa, .tar_gz, &.{.{ .name = "package/index.js", .data = "real" }});
    defer gpa.free(real);
    const tampered = try archive.buildArchive(gpa, .tar_gz, &.{.{ .name = "package/index.js", .data = "evil" }});
    defer gpa.free(tampered);
    const real_sri = try sri(gpa, real);
    defer gpa.free(real_sri);

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const registry = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer gpa.free(registry);
    const lockfile = try std.fmt.allocPrint(gpa,
        \\{{ "lockfileVersion": 1, "packages": {{ "a": ["a@1.0.0", "", {{}}, "{s}"] }} }}
    , .{real_sri});
    defer gpa.free(lockfile);
    var ws = try TestWorkspace.init(gpa, "bun.lock", lockfile);
    defer ws.deinit(gpa);
    const spec = testSpec(lockfile, registry);

    var reg: TestRegistry = .{ .server = server, .io = io, .requests = 1, .routes = &.{.{ .path = "/a/-/a-1.0.0.tgz", .body = tampered }} };
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    {
        const t = try std.Thread.spawn(.{}, TestRegistry.run, .{&reg});
        defer t.join();
        try testing.expectError(error.HashMismatch, install(io, gpa, ws.root, &ws.cas, spec, &diag));
    }
    try testing.expect(std.mem.indexOf(u8, diag.get().?, "a@1.0.0") != null);
    try testing.expect(std.mem.indexOf(u8, diag.get().?, "integrity") != null);
    try testing.expectEqual(@as(usize, 0), try ws.cas.blobCount(io));
    try testing.expectError(error.FileNotFound, ws.store.statFile(io, spec.dest_rel, .{}));
}

test "install downloads a tarball again when its cached blob fails the integrity check, and repairs the blob" {
    const gpa = testing.allocator;
    const io = testing.io;
    const real = try archive.buildArchive(gpa, .tar_gz, &.{.{ .name = "package/index.js", .data = "real" }});
    defer gpa.free(real);
    const real_sri = try sri(gpa, real);
    defer gpa.free(real_sri);

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const registry = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer gpa.free(registry);
    const lockfile = try std.fmt.allocPrint(gpa,
        \\{{ "lockfileVersion": 1, "packages": {{ "a": ["a@1.0.0", "", {{}}, "{s}"] }} }}
    , .{real_sri});
    defer gpa.free(lockfile);
    var ws = try TestWorkspace.init(gpa, "bun.lock", lockfile);
    defer ws.deinit(gpa);
    const spec = testSpec(lockfile, registry);

    const digest = Digest.fromBytes(real);
    const corrupt = try gpa.dupe(u8, real);
    defer gpa.free(corrupt);
    corrupt[corrupt.len - 1] ^= 0xff;
    try ws.cas.blobs_dir.writeFile(io, .{ .sub_path = &digest.toHex(), .data = corrupt });
    var h: [64]u8 = undefined;
    Sha512.hash(real, &h, .{});
    var index_buf: [index_dir.len + 1 + 128]u8 = undefined;
    const index_rel = try std.fmt.bufPrint(&index_buf, index_dir ++ "/{s}", .{&std.fmt.bytesToHex(h, .lower)});
    var line_buf: [96]u8 = undefined;
    try ws.store.createDirPath(io, index_dir);
    try ws.store.writeFile(io, .{ .sub_path = index_rel, .data = try std.fmt.bufPrint(&line_buf, "{s} {d}\n", .{ &digest.toHex(), digest.size_bytes }) });

    var reg: TestRegistry = .{ .server = server, .io = io, .requests = 1, .routes = &.{.{ .path = "/a/-/a-1.0.0.tgz", .body = real }} };
    {
        const t = try std.Thread.spawn(.{}, TestRegistry.run, .{&reg});
        defer t.join();
        try install(io, gpa, ws.root, &ws.cas, spec, null);
    }
    try testing.expectEqual(@as(usize, 1), reg.served.load(.monotonic));
    const index_js = try ws.tmp.dir.readFileAlloc(io, ".sindri/toolchains/store/a@1.0.0@@@1/index.js", gpa, .limited(64));
    defer gpa.free(index_js);
    try testing.expectEqualStrings("real", index_js);
    const repaired = try ws.cas.getBytes(io, gpa, digest);
    defer gpa.free(repaired);
    try testing.expectEqualSlices(u8, real, repaired);
}

test "install reports a malformed or changed lockfile without fetching" {
    const gpa = testing.allocator;
    const io = testing.io;
    const lockfile = "{ \"lockfileVersion\": 1, \"packages\": { \"a\": [\"a@1.0.0\", \"\", {}] } }";
    var ws = try TestWorkspace.init(gpa, "bun.lock", lockfile);
    defer ws.deinit(gpa);
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectError(error.InvalidLockfile, install(io, gpa, ws.root, &ws.cas, testSpec(lockfile, "http://127.0.0.1:1"), &diag));
    try testing.expect(std.mem.indexOf(u8, diag.get().?, "bun.lock") != null);

    var changed = Diagnostic.init(gpa);
    defer changed.deinit();
    try testing.expectError(error.LockfileChanged, install(io, gpa, ws.root, &ws.cas, testSpec("{}", "http://127.0.0.1:1"), &changed));
}
