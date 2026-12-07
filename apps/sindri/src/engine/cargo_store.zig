const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const local_cas = @import("../cas/local_cas.zig");
const fetch_mod = @import("../cas/fetch.zig");
const digest_mod = @import("../cas/digest.zig");
const diagnostic = @import("diagnostic.zig");
const archive = @import("archive.zig");
const cargo_lock = @import("cargo_lock.zig");
const package_store = @import("package_store.zig");

const Diagnostic = diagnostic.Diagnostic;
const Digest = digest_mod.Digest;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const layout_version = "1";
pub const default_download_base = "https://static.crates.io/crates";

pub const InstallSpec = struct {
    name: []const u8,
    lockfile: []const u8,
    lockfile_sha256: [32]u8,
    dest_rel: []const u8,
    marker: []const u8,
    download_base: []const u8 = default_download_base,
};

pub fn install(io: Io, gpa: Allocator, ws_root: []const u8, cas: *local_cas.LocalCas, spec: InstallSpec, diag: ?*Diagnostic) !void {
    const ctx: Fill = .{ .io = io, .gpa = gpa, .cas = cas, .spec = spec, .diag = diag };
    try package_store.install(io, gpa, ws_root, cas.store_path, .{
        .what = "cargo_crates",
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

    fn run(f: *const Fill, ws_dir: Io.Dir, store: Io.Dir) !void {
        const gpa = f.gpa;
        const spec = f.spec;
        const lock_bytes = try package_store.readLockfile(f.io, gpa, ws_dir, "cargo_crates", spec.name, spec.lockfile, spec.lockfile_sha256, f.diag);
        defer gpa.free(lock_bytes);
        var parse_diag = Diagnostic.init(gpa);
        defer parse_diag.deinit();
        var lock = cargo_lock.parse(gpa, lock_bytes, &parse_diag) catch |err| {
            diagnostic.report(f.diag, "cargo_crates '{s}': {s}: {s}", .{ spec.name, spec.lockfile, parse_diag.get() orelse @errorName(err) });
            return err;
        };
        defer lock.deinit();

        const jobs = try gpa.alloc(Job, lock.crates.len);
        defer gpa.free(jobs);
        for (jobs, lock.crates) |*j, c| j.* = .{ .crate = c };
        const shared: Shared = .{ .io = f.io, .gpa = gpa, .store = store, .cas = f.cas, .download_base = spec.download_base };
        try package_store.forEachParallel(Job, jobs, &shared, installCrate);

        for (jobs) |j| {
            const err = j.err orelse continue;
            var url_buf: [512]u8 = undefined;
            const url = crateUrl(&url_buf, spec.download_base, j.crate) catch "";
            if (err == error.HashMismatch)
                diagnostic.report(f.diag, "cargo_crates '{s}': crate {s} {s} from {s} does not match its Cargo.lock checksum", .{ spec.name, j.crate.name, j.crate.version, url })
            else
                diagnostic.report(f.diag, "cargo_crates '{s}': failed to {s} crate {s} {s} (from {s}): {s}{f}", .{ spec.name, j.step, j.crate.name, j.crate.version, url, @errorName(err), j.failure });
            return err;
        }
    }
};

const Job = struct {
    crate: cargo_lock.Crate,
    err: ?anyerror = null,
    failure: fetch_mod.Failure = .{},
    step: []const u8 = "",
};

const Shared = struct {
    io: Io,
    gpa: Allocator,
    store: Io.Dir,
    cas: *local_cas.LocalCas,
    download_base: []const u8,
};

fn crateUrl(buf: []u8, base: []const u8, c: cargo_lock.Crate) ![]const u8 {
    const trimmed = std.mem.trimEnd(u8, base, "/");
    return std.fmt.bufPrint(buf, "{s}/{s}/{s}-{s}.crate", .{ trimmed, c.name, c.name, c.version });
}

fn installCrate(s: *const Shared, job: *Job) !void {
    const c = job.crate;
    var url_buf: [512]u8 = undefined;
    const url = try crateUrl(&url_buf, s.download_base, c);

    job.step = "fetch";
    var file = if (s.cas.statHash(s.io, c.checksum)) |blob| cached: {
        job.step = "verify";
        break :cached try package_store.openVerified(s.io, s.cas, blob, Sha256, c.checksum) orelse retry: {
            const hex = blob.toHex();
            s.cas.blobs_dir.deleteFile(s.io, &hex) catch {};
            break :retry try fetchVerified(s, url, c.checksum, &job.failure);
        };
    } else try fetchVerified(s, url, c.checksum, &job.failure);
    defer file.close(s.io);

    job.step = "unpack";
    var dir_buf: [256]u8 = undefined;
    const dir_name = try c.dirName(&dir_buf);
    try s.store.createDirPath(s.io, dir_name);
    var dest = try s.store.openDir(s.io, dir_name, .{});
    defer dest.close(s.io);
    var read_buf: [64 * 1024]u8 = undefined;
    var reader = file.reader(s.io, &read_buf);
    try archive.extractWith(s.io, s.gpa, &reader, .tar_gz, dest, null, .{ .strip_components = 1, .npm = true });

    var json_buf: [128]u8 = undefined;
    const json = try std.fmt.bufPrint(&json_buf, "{{\"files\":{{}},\"package\":\"{s}\"}}", .{&std.fmt.bytesToHex(c.checksum, .lower)});
    try dest.writeFile(s.io, .{ .sub_path = ".cargo-checksum.json", .data = json });
}

fn fetchVerified(s: *const Shared, url: []const u8, checksum: [32]u8, failure: *fetch_mod.Failure) !Io.File {
    var fetcher = fetch_mod.Fetcher.init(s.io, s.gpa, s.cas);
    var attempt: usize = 1;
    while (true) : (attempt += 1) {
        if (fetcher.fetchPinned(url, Sha256, checksum)) |p| return p.file else |err| switch (err) {
            error.HashMismatch, error.OutOfMemory => return err,
            else => if (attempt == package_store.fetch_attempts) {
                failure.* = fetcher.last_failure;
                failure.attempts = attempt;
                return err;
            },
        }
    }
}

const testing = std.testing;
const externals = @import("externals.zig");
const TestRegistry = package_store.TestRegistry;
const TestWorkspace = package_store.TestWorkspace;

fn sha256Hex(bytes: []const u8) [64]u8 {
    var h: [32]u8 = undefined;
    Sha256.hash(bytes, &h, .{});
    return std.fmt.bytesToHex(h, .lower);
}

fn testSpec(lockfile: []const u8, base: []const u8) InstallSpec {
    var h: [32]u8 = undefined;
    Sha256.hash(lockfile, &h, .{});
    return .{
        .name = "cargo_crates",
        .lockfile = "Cargo.lock",
        .lockfile_sha256 = h,
        .dest_rel = "toolchains/crates",
        .marker = "store-key",
        .download_base = base,
    };
}

fn listen(io: Io) !Io.net.Server {
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    return addr.listen(io, .{ .reuse_address = true });
}

test "install lays out every crates.io crate as a read-only Cargo directory source and reuses the CAS" {
    const gpa = testing.allocator;
    const io = testing.io;
    const derive = try archive.buildArchive(gpa, .tar_gz, &.{
        .{ .name = "my_derive-1.0.0/Cargo.toml", .data = "[package]\nname = \"my_derive\"\n" },
        .{ .name = "my_derive-1.0.0/src/lib.rs", .data = "// proc macro" },
        .{ .name = "my_derive-1.0.0/build.sh", .data = "#!/bin/sh", .mode = 0o755 },
        .{ .name = "my_derive-1.0.0/src/alias.rs", .data = "lib.rs", .kind = .symlink },
    });
    defer gpa.free(derive);
    const winapi = try archive.buildArchive(gpa, .tar_gz, &.{.{ .name = "winapi-0.3.9/src/lib.rs", .data = "// windows only" }});
    defer gpa.free(winapi);
    const derive_sum = sha256Hex(derive);
    const winapi_sum = sha256Hex(winapi);

    var server = try listen(io);
    defer server.deinit(io);
    const base = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/crates/", .{server.socket.address.getPort()});
    defer gpa.free(base);
    const lockfile = try std.fmt.allocPrint(gpa,
        \\version = 4
        \\
        \\[[package]]
        \\name = "app"
        \\version = "0.1.0"
        \\dependencies = [
        \\ "my_derive",
        \\ "winapi",
        \\]
        \\
        \\[[package]]
        \\name = "my_derive"
        \\version = "1.0.0"
        \\source = "registry+https://github.com/rust-lang/crates.io-index"
        \\checksum = "{s}"
        \\
        \\[[package]]
        \\name = "winapi"
        \\version = "0.3.9"
        \\source = "sparse+https://index.crates.io/"
        \\checksum = "{s}"
        \\
    , .{ &derive_sum, &winapi_sum });
    defer gpa.free(lockfile);

    var ws = try TestWorkspace.init(gpa, "Cargo.lock", lockfile);
    defer ws.deinit(gpa);
    const spec = testSpec(lockfile, base);

    var reg: TestRegistry = .{ .server = server, .io = io, .requests = 2, .routes = &.{
        .{ .path = "/crates/my_derive/my_derive-1.0.0.crate", .body = derive },
        .{ .path = "/crates/winapi/winapi-0.3.9.crate", .body = winapi },
    } };
    {
        const t = try std.Thread.spawn(.{}, TestRegistry.run, .{&reg});
        defer t.join();
        try install(io, gpa, ws.root, &ws.cas, spec, null);
    }
    try testing.expectEqual(@as(usize, 2), reg.served.load(.monotonic));

    var store = try ws.store.openDir(io, spec.dest_rel, .{});
    defer store.close(io);
    const lib = try store.readFileAlloc(io, "my_derive-1.0.0/src/lib.rs", gpa, .limited(64));
    defer gpa.free(lib);
    try testing.expectEqualStrings("// proc macro", lib);
    const checksum_json = try store.readFileAlloc(io, "my_derive-1.0.0/.cargo-checksum.json", gpa, .limited(256));
    defer gpa.free(checksum_json);
    const expected_json = try std.fmt.allocPrint(gpa, "{{\"files\":{{}},\"package\":\"{s}\"}}", .{&derive_sum});
    defer gpa.free(expected_json);
    try testing.expectEqualStrings(expected_json, checksum_json);
    _ = try store.statFile(io, "winapi-0.3.9/src/lib.rs", .{});
    try testing.expectError(error.FileNotFound, store.statFile(io, "my_derive-1.0.0/src/alias.rs", .{}));
    try testing.expectError(error.FileNotFound, store.statFile(io, "app-0.1.0", .{}));
    if (Io.File.Permissions.has_executable_bit) {
        try testing.expectEqual(@as(u32, 0o444), (try store.statFile(io, "my_derive-1.0.0/src/lib.rs", .{})).permissions.toMode() & 0o777);
        try testing.expectEqual(@as(u32, 0o555), (try store.statFile(io, "my_derive-1.0.0/build.sh", .{})).permissions.toMode() & 0o777);
        try testing.expectEqual(@as(u32, 0o444), (try store.statFile(io, "my_derive-1.0.0/.cargo-checksum.json", .{})).permissions.toMode() & 0o777);
        try testing.expectEqual(@as(u32, 0o555), (try store.statFile(io, "my_derive-1.0.0/src", .{})).permissions.toMode() & 0o777);
        try testing.expectEqual(@as(u32, 0o555), (try ws.store.statFile(io, spec.dest_rel, .{})).permissions.toMode() & 0o777);
    }

    try install(io, gpa, ws.root, &ws.cas, spec, null);
    externals.deleteTreeForce(io, ws.store, spec.dest_rel);
    try install(io, gpa, ws.root, &ws.cas, spec, null);
    try testing.expectEqual(@as(usize, 2), reg.served.load(.monotonic));
    const again = try ws.tmp.dir.readFileAlloc(io, ".sindri/toolchains/crates/my_derive-1.0.0/src/lib.rs", gpa, .limited(64));
    defer gpa.free(again);
    try testing.expectEqualStrings(lib, again);
}

test "install refuses a crate that does not match its Cargo.lock checksum" {
    const gpa = testing.allocator;
    const io = testing.io;
    const real = try archive.buildArchive(gpa, .tar_gz, &.{.{ .name = "a-1.0.0/src/lib.rs", .data = "real" }});
    defer gpa.free(real);
    const tampered = try archive.buildArchive(gpa, .tar_gz, &.{.{ .name = "a-1.0.0/src/lib.rs", .data = "evil" }});
    defer gpa.free(tampered);

    var server = try listen(io);
    defer server.deinit(io);
    const base = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer gpa.free(base);
    const lockfile = try std.fmt.allocPrint(gpa,
        \\version = 4
        \\[[package]]
        \\name = "a"
        \\version = "1.0.0"
        \\source = "registry+https://github.com/rust-lang/crates.io-index"
        \\checksum = "{s}"
    , .{&sha256Hex(real)});
    defer gpa.free(lockfile);
    var ws = try TestWorkspace.init(gpa, "Cargo.lock", lockfile);
    defer ws.deinit(gpa);
    const spec = testSpec(lockfile, base);

    var reg: TestRegistry = .{ .server = server, .io = io, .requests = 1, .routes = &.{.{ .path = "/a/a-1.0.0.crate", .body = tampered }} };
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    {
        const t = try std.Thread.spawn(.{}, TestRegistry.run, .{&reg});
        defer t.join();
        try testing.expectError(error.HashMismatch, install(io, gpa, ws.root, &ws.cas, spec, &diag));
    }
    try testing.expect(std.mem.indexOf(u8, diag.get().?, "crate a 1.0.0") != null);
    try testing.expect(std.mem.indexOf(u8, diag.get().?, "checksum") != null);
    try testing.expectEqual(@as(usize, 0), try ws.cas.blobCount(io));
    try testing.expectError(error.FileNotFound, ws.store.statFile(io, spec.dest_rel, .{}));
}

test "install re-checks a CAS blob before extracting it" {
    const gpa = testing.allocator;
    const io = testing.io;
    const real = try archive.buildArchive(gpa, .tar_gz, &.{.{ .name = "a-1.0.0/src/lib.rs", .data = "real" }});
    defer gpa.free(real);
    const sum = sha256Hex(real);
    const lockfile = try std.fmt.allocPrint(gpa,
        \\version = 4
        \\[[package]]
        \\name = "a"
        \\version = "1.0.0"
        \\source = "registry+https://github.com/rust-lang/crates.io-index"
        \\checksum = "{s}"
    , .{&sum});
    defer gpa.free(lockfile);
    var ws = try TestWorkspace.init(gpa, "Cargo.lock", lockfile);
    defer ws.deinit(gpa);
    try ws.cas.blobs_dir.writeFile(io, .{ .sub_path = &sum, .data = real[0 .. real.len - 1] });

    var server = try listen(io);
    defer server.deinit(io);
    const base = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer gpa.free(base);
    var reg: TestRegistry = .{ .server = server, .io = io, .requests = 1, .routes = &.{.{ .path = "/a/a-1.0.0.crate", .body = real }} };
    {
        const t = try std.Thread.spawn(.{}, TestRegistry.run, .{&reg});
        defer t.join();
        try install(io, gpa, ws.root, &ws.cas, testSpec(lockfile, base), null);
    }
    try testing.expectEqual(@as(usize, 1), reg.served.load(.monotonic));
    const lib = try ws.tmp.dir.readFileAlloc(io, ".sindri/toolchains/crates/a-1.0.0/src/lib.rs", gpa, .limited(64));
    defer gpa.free(lib);
    try testing.expectEqualStrings("real", lib);
    const repaired = try ws.cas.getBytes(io, gpa, Digest.fromBytes(real));
    defer gpa.free(repaired);
    try testing.expectEqualSlices(u8, real, repaired);
}

test "install reports unsupported sources and a changed lockfile without fetching" {
    const gpa = testing.allocator;
    const io = testing.io;
    const lockfile =
        \\version = 4
        \\[[package]]
        \\name = "gitdep"
        \\version = "0.1.0"
        \\source = "git+https://github.com/example/gitdep#abc"
    ;
    var ws = try TestWorkspace.init(gpa, "Cargo.lock", lockfile);
    defer ws.deinit(gpa);
    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try testing.expectError(error.UnsupportedSource, install(io, gpa, ws.root, &ws.cas, testSpec(lockfile, "http://127.0.0.1:1"), &diag));
    try testing.expect(std.mem.indexOf(u8, diag.get().?, "cargo_crates 'cargo_crates': Cargo.lock:") != null);
    try testing.expect(std.mem.indexOf(u8, diag.get().?, "gitdep 0.1.0") != null);

    var changed = Diagnostic.init(gpa);
    defer changed.deinit();
    try testing.expectError(error.LockfileChanged, install(io, gpa, ws.root, &ws.cas, testSpec("version = 4\n", "http://127.0.0.1:1"), &changed));
    try testing.expect(std.mem.indexOf(u8, changed.get().?, "changed during the build") != null);
}
