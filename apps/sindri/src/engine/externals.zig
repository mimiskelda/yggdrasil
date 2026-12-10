const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const workspace_mod = @import("../loader/workspace.zig");
const local_cas = @import("../cas/local_cas.zig");
const fetch_mod = @import("../cas/fetch.zig");
const digest_mod = @import("../cas/digest.zig");
const diagnostic = @import("diagnostic.zig");
const wasm_host = @import("../rule_host/wasm_host.zig");
const archive_mod = @import("archive.zig");
const package_store = @import("package_store.zig");

const Diagnostic = diagnostic.Diagnostic;
pub const ExternalDir = wasm_host.ExternalDir;

pub const ExternalsError = error{
    UnknownExternal,
    ToolExtractionFailed,
    InvalidExternalSha256,
    UnsupportedArchiveFormat,
};

pub const sha_prefix_len = 12;

pub fn toolDirRel(allocator: Allocator, name: []const u8, sha256: []const u8) (Allocator.Error || ExternalsError)![]u8 {
    if (sha256.len < sha_prefix_len) return error.InvalidExternalSha256;
    var prefix: [sha_prefix_len]u8 = undefined;
    for (sha256[0..sha_prefix_len], 0..) |ch, i| {
        if (!std.ascii.isHex(ch)) return error.InvalidExternalSha256;
        prefix[i] = std.ascii.toLower(ch);
    }
    return std.fmt.allocPrint(allocator, ".sindri/tools/{s}-{s}", .{ name, &prefix });
}

pub fn buildExternalDirs(allocator: Allocator, ws_config: *const workspace_mod.WorkspaceConfig) ![]ExternalDir {
    var out: std.ArrayList(ExternalDir) = .empty;
    for (ws_config.externals) |h| try out.append(allocator, .{
        .name = h.name,
        .dir = try toolDirRel(allocator, h.name, h.sha256),
    });
    return out.toOwnedSlice(allocator);
}

pub fn resolveRequested(
    ws_config: *const workspace_mod.WorkspaceConfig,
    name: []const u8,
    requested_by: []const u8,
    diag: ?*Diagnostic,
) ExternalsError!workspace_mod.HttpArchiveSpec {
    return ws_config.findExternal(name) orelse {
        diagnostic.report(diag, "rule for {s} requested external '{s}', which is not declared in WORKSPACE.kdl", .{ requested_by, name });
        return error.UnknownExternal;
    };
}

pub fn ensureRequested(
    io: Io,
    gpa: Allocator,
    ws_root: []const u8,
    ws_config: *const workspace_mod.WorkspaceConfig,
    cas: *local_cas.LocalCas,
    names: []const []const u8,
    requested_by: []const u8,
    diag: ?*Diagnostic,
) !void {
    for (names) |name| _ = try resolveRequested(ws_config, name, requested_by, diag);
    for (names) |name| {
        const spec = try resolveRequested(ws_config, name, requested_by, diag);
        try ensureHttpArchiveExtracted(io, gpa, ws_root, cas, spec, diag);
    }
}

pub fn ensureHttpArchiveExtracted(
    io: Io,
    gpa: Allocator,
    ws_root: []const u8,
    cas: *local_cas.LocalCas,
    spec: workspace_mod.HttpArchiveSpec,
    diag: ?*Diagnostic,
) !void {
    const tools_rel = toolDirRel(gpa, spec.name, spec.sha256) catch |err| {
        if (err == error.InvalidExternalSha256)
            diagnostic.report(diag, "external '{s}' has an invalid sha256 '{s}'", .{ spec.name, spec.sha256 });
        return err;
    };
    defer gpa.free(tools_rel);
    try installArchive(io, gpa, ws_root, cas, .{
        .what = "external",
        .name = spec.name,
        .url = spec.url,
        .sha256 = spec.sha256,
        .dest_rel = tools_rel,
    }, diag);
}

pub const ArchiveSource = struct {
    url: []const u8,
    sha256: []const u8,
    exclude: []const []const u8 = &.{},
};

pub const InstallSpec = struct {
    what: []const u8,
    name: []const u8,
    url: []const u8 = "",
    sha256: []const u8 = "",
    archives: []const ArchiveSource = &.{},
    marker: ?[]const u8 = null,
    dest_rel: []const u8,
    strip_components: u32 = 0,
    read_only: bool = false,
};

pub const marker_name = ".extracted";

pub fn installArchive(
    io: Io,
    gpa: Allocator,
    ws_root: []const u8,
    cas: *local_cas.LocalCas,
    spec: InstallSpec,
    diag: ?*Diagnostic,
) !void {
    const tools_rel = spec.dest_rel;
    const single = [_]ArchiveSource{.{ .url = spec.url, .sha256 = spec.sha256 }};
    const sources: []const ArchiveSource = if (spec.archives.len > 0) spec.archives else &single;
    for (sources) |src| {
        _ = digest_mod.Digest.parseHexHash(src.sha256) catch {
            diagnostic.report(diag, "{s} '{s}' has an invalid sha256 '{s}'", .{ spec.what, spec.name, src.sha256 });
            return error.InvalidExternalSha256;
        };
    }
    std.debug.assert(spec.marker != null or sources.len == 1);
    const expected_hex = spec.marker orelse sources[0].sha256;

    var ws_dir = try Io.Dir.openDirAbsolute(io, ws_root, .{});
    defer ws_dir.close(io);

    const Fill = struct {
        gpa: Allocator,
        cas: *local_cas.LocalCas,
        spec: InstallSpec,
        sources: []const ArchiveSource,
        diag: ?*Diagnostic,

        fn run(f: *const @This(), io_: Io, tmp_dir: Io.Dir) !void {
            const jobs = try f.gpa.alloc(FetchJob, f.sources.len);
            defer f.gpa.free(jobs);
            for (jobs, f.sources) |*j, src| j.* = .{ .src = src };
            const ctx: FetchAll = .{ .io = io_, .gpa = f.gpa, .cas = f.cas, .spec = f.spec };
            try package_store.forEachParallel(FetchJob, jobs, &ctx, FetchAll.one);
            for (jobs) |j| if (j.err) |err| {
                if (j.mismatch)
                    diagnostic.report(f.diag, "{s} '{s}': {s} does not match its pinned sha256", .{ f.spec.what, f.spec.name, j.src.url })
                else
                    diagnostic.report(f.diag, "failed to fetch {s} '{s}' from {s}: {s}{f}", .{ f.spec.what, f.spec.name, j.src.url, @errorName(err), j.failure });
                return err;
            };
            for (jobs) |j| try extract(io_, f.gpa, f.cas, f.spec, j.src, j.fetched.?, f.sources.len > 1, tmp_dir, f.diag);
        }
    };
    const fill: Fill = .{ .gpa = gpa, .cas = cas, .spec = spec, .sources = sources, .diag = diag };
    try installDir(io, gpa, ws_dir, .{
        .what = spec.what,
        .name = spec.name,
        .dest_rel = tools_rel,
        .marker = expected_hex,
        .read_only = spec.read_only,
    }, "extract", .{
        .read_only_failed = "failed to make {s} '{s}' read-only: {s}",
        .publish_failed = "failed to move extracted {s} '{s}' into {s}: {s}",
    }, &fill, Fill.run, diag);
}

pub const DirInstall = struct {
    what: []const u8,
    name: []const u8,
    dest_rel: []const u8,
    marker: []const u8,
    read_only: bool,
    tree_read_only: ?*const bool = null,
};

pub const DirInstallMessages = struct {
    read_only_failed: []const u8,
    publish_failed: []const u8,
};

pub fn installDir(
    io: Io,
    gpa: Allocator,
    dir: Io.Dir,
    install: DirInstall,
    comptime temp_prefix: []const u8,
    comptime messages: DirInstallMessages,
    ctx: anytype,
    comptime fill: anytype,
    diag: ?*Diagnostic,
) !void {
    const marker_rel = try std.fmt.allocPrint(gpa, "{s}/" ++ marker_name, .{install.dest_rel});
    defer gpa.free(marker_rel);
    if (installState(io, dir, marker_rel, install.marker, install.read_only) == .complete) return;

    const parent = Io.Dir.path.dirname(install.dest_rel).?;
    try dir.createDirPath(io, parent);
    const install_lock = try lockInstall(io, gpa, dir, install.dest_rel);
    defer install_lock.close(io);
    switch (installState(io, dir, marker_rel, install.marker, install.read_only)) {
        .complete => return,
        .unsealed => return seal(io, dir, install.dest_rel, marker_rel),
        .missing => {},
    }
    var tmp_name_buf: [64]u8 = undefined;
    const tmp_rel = try std.fmt.allocPrint(gpa, "{s}/.tmp-{s}", .{ parent, local_cas.LocalCas.nextTempName(temp_prefix, &tmp_name_buf) });
    defer gpa.free(tmp_rel);
    deleteTreeForce(io, dir, tmp_rel);
    try dir.createDirPath(io, tmp_rel);
    var keep_tmp = false;
    defer if (!keep_tmp) deleteTreeForce(io, dir, tmp_rel);
    {
        var tmp_dir = try dir.openDir(io, tmp_rel, .{ .iterate = true });
        defer tmp_dir.close(io);
        try fill(ctx, io, tmp_dir);
        finishTemp(io, tmp_dir, install.marker, install.read_only and (if (install.tree_read_only) |t| t.* else true)) catch |err| {
            diagnostic.report(diag, messages.read_only_failed, .{ install.what, install.name, @errorName(err) });
            return err;
        };
    }

    publish(io, dir, tmp_rel, install.dest_rel, marker_rel, install.read_only) catch |err| {
        diagnostic.report(diag, messages.publish_failed, .{ install.what, install.name, install.dest_rel, @errorName(err) });
        return err;
    };
    keep_tmp = true;
}

pub const InstallState = enum {
    complete,
    unsealed,
    missing,
};

pub fn installState(io: Io, dir: Io.Dir, marker_rel: []const u8, expected_hex: []const u8, read_only: bool) InstallState {
    const file = dir.openFile(io, marker_rel, .{}) catch return .missing;
    defer file.close(io);
    const sealed = if (!read_only or !Io.File.Permissions.has_executable_bit)
        true
    else if (file.stat(io)) |st|
        st.permissions.toMode() & 0o222 == 0
    else |_|
        return .missing;
    var buf: [256]u8 = undefined;
    const n = file.readStreaming(io, &.{&buf}) catch return .missing;
    if (n == buf.len or !std.mem.eql(u8, std.mem.trim(u8, buf[0..n], " \t\r\n"), expected_hex)) return .missing;
    return if (sealed) .complete else .unsealed;
}

pub fn finishTemp(io: Io, tmp_dir: Io.Dir, marker: []const u8, read_only: bool) !void {
    if (read_only) try makeChildrenReadOnly(io, tmp_dir);
    tmp_dir.deleteFile(io, marker_name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try tmp_dir.writeFile(io, .{ .sub_path = marker_name, .data = marker });
    if (read_only and Io.File.Permissions.has_executable_bit)
        try tmp_dir.setFilePermissions(io, marker_name, Io.File.Permissions.fromMode(0o644), .{});
}

pub fn publish(io: Io, dir: Io.Dir, tmp_rel: []const u8, dest_rel: []const u8, marker_rel: []const u8, read_only: bool) !void {
    deleteTreeForce(io, dir, dest_rel);
    try Io.Dir.rename(dir, tmp_rel, dir, dest_rel, io);
    if (read_only) try seal(io, dir, dest_rel, marker_rel);
}

pub fn seal(io: Io, dir: Io.Dir, dest_rel: []const u8, marker_rel: []const u8) !void {
    if (!Io.File.Permissions.has_executable_bit) return;
    try dir.setFilePermissions(io, dest_rel, Io.File.Permissions.fromMode(0o555), .{});
    try dir.setFilePermissions(io, marker_rel, Io.File.Permissions.fromMode(0o444), .{});
}

pub fn lockInstall(io: Io, gpa: Allocator, dir: Io.Dir, dest_rel: []const u8) !Io.File {
    const parent = Io.Dir.path.dirname(dest_rel) orelse ".";
    const lock_rel = try std.fmt.allocPrint(gpa, "{s}/" ++ lock_prefix ++ "{s}", .{ parent, Io.Dir.path.basename(dest_rel) });
    defer gpa.free(lock_rel);
    const file = try @import("../cas/store_dir.zig").openLockFile(io, dir, lock_rel);
    errdefer file.close(io);
    try file.lock(io, .exclusive);
    return file;
}

pub const lock_prefix = ".lock-";

const FetchJob = struct {
    src: ArchiveSource,
    fetched: ?fetch_mod.FetchResult = null,
    failure: fetch_mod.Failure = .{},
    mismatch: bool = false,
    err: ?anyerror = null,
};

const FetchAll = struct {
    io: Io,
    gpa: Allocator,
    cas: *local_cas.LocalCas,
    spec: InstallSpec,

    fn one(c: *const FetchAll, job: *FetchJob) !void {
        var fetcher = fetch_mod.Fetcher.init(c.io, c.gpa, c.cas);
        const fetched = fetcher.fetchHttpArchive(.{ .name = c.spec.name, .url = job.src.url, .sha256 = job.src.sha256 }) catch |err| {
            job.failure = fetcher.last_failure;
            return err;
        };
        const expected = try digest_mod.Digest.parseHexHash(job.src.sha256);
        if (!std.mem.eql(u8, &fetched.digest.hash, &expected)) {
            job.mismatch = true;
            return error.HashMismatch;
        }
        job.fetched = fetched;
    }
};

fn extract(
    io: Io,
    gpa: Allocator,
    cas: *local_cas.LocalCas,
    spec: InstallSpec,
    src: ArchiveSource,
    fetched: fetch_mod.FetchResult,
    merged: bool,
    dest: Io.Dir,
    diag: ?*Diagnostic,
) !void {
    const expected_hash = fetched.digest.hash;
    const expected_hex = std.fmt.bytesToHex(expected_hash, .lower);
    var blob = cas.blobs_dir.openFile(io, &expected_hex, .{}) catch |err| {
        diagnostic.report(diag, "{s} '{s}': cannot open the CAS blob of {s}: {s}", .{ spec.what, spec.name, src.url, @errorName(err) });
        return err;
    };
    defer blob.close(io);
    var read_buf: [64 * 1024]u8 = undefined;
    var blob_reader = blob.reader(io, &read_buf);
    if (fetched.cache_hit) {
        const actual_hash = try sha256Of(&blob_reader);
        if (!std.mem.eql(u8, &actual_hash, &expected_hash)) {
            cas.blobs_dir.deleteFile(io, &expected_hex) catch {};
            diagnostic.report(diag, "{s} '{s}': cached archive {s} does not match its pinned sha256 (got {s}); removed it from the CAS without extracting, rerun to download it again", .{ spec.what, spec.name, src.url, &std.fmt.bytesToHex(actual_hash, .lower) });
            return error.HashMismatch;
        }
        try blob_reader.seekTo(0);
    }
    var head: [archive_mod.magic_len]u8 = undefined;
    const head_n = blob_reader.interface.readSliceShort(&head) catch |err| return blob_reader.err orelse err;
    const format = archive_mod.detectFormat(src.url, head[0..head_n]) orelse {
        diagnostic.report(diag, "{s} '{s}': cannot tell the archive format of {s} (supported: .zip, .tar, .tar.gz/.tgz, .tar.xz/.txz, .tar.zst/.tzst)", .{ spec.what, spec.name, src.url });
        return error.UnsupportedArchiveFormat;
    };

    var report: archive_mod.EntryReport = .{};
    archive_mod.extractWith(io, gpa, &blob_reader, format, dest, &report, .{ .strip_components = spec.strip_components, .exclude = src.exclude }) catch |err| {
        const entry = report.name() orelse "";
        if (err == error.ArchiveEntryExists and merged)
            diagnostic.report(diag, "{s} '{s}': {s} writes '{s}', which an earlier archive (or entry) already wrote; add an `exclude` glob to one of the archives to drop it", .{ spec.what, spec.name, src.url, entry })
        else if (report.name() != null)
            diagnostic.report(diag, "failed to extract {s} '{s}' ({s}) at entry '{s}': {s}", .{ spec.what, spec.name, format.label(), entry, @errorName(err) })
        else
            diagnostic.report(diag, "failed to extract {s} '{s}' ({s}): {s}", .{ spec.what, spec.name, format.label(), @errorName(err) });
        return if (err == error.ArchiveEntryExists and merged) err else error.ToolExtractionFailed;
    };
}

pub fn makeChildrenReadOnly(io: Io, dir: Io.Dir) !void {
    if (!Io.File.Permissions.has_executable_bit) return;
    var it = dir.iterate();
    while (try it.next(io)) |entry| switch (entry.kind) {
        .directory => {
            var sub = try dir.openDir(io, entry.name, .{ .iterate = true });
            defer sub.close(io);
            try makeChildrenReadOnly(io, sub);
            try sub.setPermissions(io, Io.File.Permissions.fromMode(0o555));
        },
        .file => {
            const st = try dir.statFile(io, entry.name, .{});
            const mode: std.posix.mode_t = if (st.permissions.toMode() & 0o111 != 0) 0o555 else 0o444;
            try dir.setFilePermissions(io, entry.name, Io.File.Permissions.fromMode(mode), .{});
        },
        else => {},
    };
}

pub fn deleteTreeForce(io: Io, ws_dir: Io.Dir, rel: []const u8) void {
    ws_dir.deleteTree(io, rel) catch {
        if (Io.File.Permissions.has_executable_bit)
            ws_dir.setFilePermissions(io, rel, Io.File.Permissions.fromMode(0o755), .{}) catch {};
        if (ws_dir.openDir(io, rel, .{ .iterate = true })) |d_val| {
            var d = d_val;
            makeWritableRecursive(io, d);
            d.close(io);
        } else |_| {}
        ws_dir.deleteTree(io, rel) catch {};
    };
}

fn makeWritableRecursive(io: Io, dir: Io.Dir) void {
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .directory) {
            if (Io.File.Permissions.has_executable_bit)
                dir.setFilePermissions(io, entry.name, Io.File.Permissions.fromMode(0o755), .{}) catch {};
            if (dir.openDir(io, entry.name, .{ .iterate = true })) |sub_val| {
                var sub = sub_val;
                makeWritableRecursive(io, sub);
                sub.close(io);
            } else |_| {}
        }
    }
}

fn sha256Of(fr: *Io.File.Reader) ![32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    while (true) {
        const chunk = fr.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return fr.err.?,
        };
        hasher.update(chunk);
        fr.interface.toss(chunk.len);
    }
    return hasher.finalResult();
}

test {
    _ = archive_mod;
}

test "deleteTreeForce removes a tree whose directories lack read, write or search permission" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "t/a/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "t/a/b/f", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "t/g", .data = "x" });
    try tmp.dir.setFilePermissions(io, "t/a/b", Io.File.Permissions.fromMode(0o555), .{});
    try tmp.dir.setFilePermissions(io, "t/a", Io.File.Permissions.fromMode(0o000), .{});
    try tmp.dir.setFilePermissions(io, "t", Io.File.Permissions.fromMode(0o000), .{});
    deleteTreeForce(io, tmp.dir, "t");
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "t", .{}));
}

test "toolDirRel uses the lowercased 12-char sha256 prefix and rejects malformed digests" {
    const gpa = std.testing.allocator;
    const rel = try toolDirRel(gpa, "tool_macos_arm64", "AFD61F2D3BE7aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    defer gpa.free(rel);
    try std.testing.expectEqualStrings(".sindri/tools/tool_macos_arm64-afd61f2d3be7", rel);
    try std.testing.expectError(error.InvalidExternalSha256, toolDirRel(gpa, "x", "abc"));
    try std.testing.expectError(error.InvalidExternalSha256, toolDirRel(gpa, "x", "zzzzzzzzzzzzzzzz"));
}

test "buildExternalDirs lists every http_archive external, and unknown externals are rejected" {
    const gpa = std.testing.allocator;
    var ws = try workspace_mod.parse(gpa,
        \\external {
        \\    http_archive "tool_a" {
        \\        url "https://example.invalid/a.tar.gz"
        \\        sha256 "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        \\    }
        \\}
    );
    defer ws.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const dirs = try buildExternalDirs(arena.allocator(), &ws);
    try std.testing.expectEqual(@as(usize, 1), dirs.len);
    try std.testing.expectEqualStrings("tool_a", dirs[0].name);
    try std.testing.expectEqualStrings(".sindri/tools/tool_a-0123456789ab", dirs[0].dir);

    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.UnknownExternal, resolveRequested(&ws, "nope", "//a:b", &diag));
    try std.testing.expect(std.mem.find(u8, diag.get().?, "'nope'") != null);
}

test "ensureRequested extracts a CAS-cached http_archive once into its tool dir" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    try tmp.dir.createDirPath(io, "payload/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "payload/bin/tool", .data = "#!/bin/sh\necho hi\n" });
    const payload_abs = try Io.Dir.path.join(gpa, &.{ root, "payload" });
    defer gpa.free(payload_abs);
    const archive_abs = try Io.Dir.path.join(gpa, &.{ root, "tool.tar.gz" });
    defer gpa.free(archive_abs);
    const tar = try std.process.run(gpa, io, .{ .argv = &.{ "tar", "-czf", archive_abs, "-C", payload_abs, "bin" } });
    gpa.free(tar.stdout);
    gpa.free(tar.stderr);
    try std.testing.expect(tar.term.success());

    var cas = try local_cas.LocalCas.init(io, gpa, root);
    defer cas.deinit(io);
    const archive = try tmp.dir.readFileAlloc(io, "tool.tar.gz", gpa, .unlimited);
    defer gpa.free(archive);
    const digest = try cas.putBytes(io, archive);
    const hex = digest.toHex();

    const ws_src = try std.fmt.allocPrint(gpa,
        \\external {{
        \\    http_archive "tool_a" {{
        \\        url "http://127.0.0.1:1/unreachable.tar.gz"
        \\        sha256 "{s}"
        \\    }}
        \\}}
    , .{&hex});
    defer gpa.free(ws_src);
    var ws = try workspace_mod.parse(gpa, ws_src);
    defer ws.deinit();

    try ensureRequested(io, gpa, root, &ws, &cas, &.{"tool_a"}, "//t:t", null);

    const tool_rel = try std.fmt.allocPrint(gpa, ".sindri/tools/tool_a-{s}/bin/tool", .{hex[0..12]});
    defer gpa.free(tool_rel);
    const extracted = try tmp.dir.readFileAlloc(io, tool_rel, gpa, .limited(1024));
    defer gpa.free(extracted);
    try std.testing.expectEqualStrings("#!/bin/sh\necho hi\n", extracted);

    var blob_buf: [128]u8 = undefined;
    try tmp.dir.deleteFile(io, try std.fmt.bufPrint(&blob_buf, ".sindri/cas/blobs/{s}", .{&hex}));
    try ensureRequested(io, gpa, root, &ws, &cas, &.{"tool_a"}, "//t:t", null);
}

const ExternalFixture = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    cas: local_cas.LocalCas,
    ws: workspace_mod.WorkspaceConfig,
    hex: [64]u8,

    fn init(fx: *ExternalFixture, bytes: []const u8, url_suffix: []const u8) !void {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        fx.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(fx.root);
        fx.cas = try local_cas.LocalCas.init(io, gpa, fx.root);
        errdefer fx.cas.deinit(io);
        fx.hex = (try fx.cas.putBytes(io, bytes)).toHex();
        const ws_src = try std.fmt.allocPrint(gpa,
            \\external {{
            \\    http_archive "tool_a" {{
            \\        url "http://127.0.0.1:1/tool{s}"
            \\        sha256 "{s}"
            \\    }}
            \\}}
        , .{ url_suffix, &fx.hex });
        defer gpa.free(ws_src);
        fx.ws = try workspace_mod.parse(gpa, ws_src);
    }

    fn deinit(fx: *ExternalFixture) void {
        fx.ws.deinit();
        fx.cas.deinit(std.testing.io);
        std.testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn ensure(fx: *ExternalFixture, diag: ?*Diagnostic) !void {
        try ensureRequested(std.testing.io, std.testing.allocator, fx.root, &fx.ws, &fx.cas, &.{"tool_a"}, "//t:t", diag);
    }

    fn toolPath(fx: *const ExternalFixture, buf: []u8, sub: []const u8) ![]const u8 {
        return std.fmt.bufPrint(buf, ".sindri/tools/tool_a-{s}{s}", .{ fx.hex[0..12], sub });
    }

    fn toolsDirEntryCount(fx: *ExternalFixture) !usize {
        const io = std.testing.io;
        var dir = fx.tmp.dir.openDir(io, ".sindri/tools", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        defer dir.close(io);
        var n: usize = 0;
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            if (!std.mem.startsWith(u8, e.name, lock_prefix)) n += 1;
        }
        return n;
    }
};

test "ensureRequested extracts a zip natively, keeps the executable bit and replaces a stale tool dir" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const zip = try archive_mod.buildArchive(gpa, .zip, &.{
        .{ .name = "tofu", .data = "#!/bin/sh\necho tofu\n", .mode = 0o755 },
        .{ .name = "LICENSE", .data = "MPL-2.0\n" },
    });
    defer gpa.free(zip);
    var fx: ExternalFixture = undefined;
    try fx.init(zip, "_1.8.0_linux_amd64.zip");
    defer fx.deinit();

    var buf: [128]u8 = undefined;
    try fx.tmp.dir.createDirPath(io, try fx.toolPath(&buf, ""));
    try fx.tmp.dir.writeFile(io, .{ .sub_path = try fx.toolPath(&buf, "/stale"), .data = "x" });

    try fx.ensure(null);

    const tofu = try fx.tmp.dir.readFileAlloc(io, try fx.toolPath(&buf, "/tofu"), gpa, .limited(1024));
    defer gpa.free(tofu);
    try std.testing.expectEqualStrings("#!/bin/sh\necho tofu\n", tofu);
    if (Io.File.Permissions.has_executable_bit) {
        const st = try fx.tmp.dir.statFile(io, try fx.toolPath(&buf, "/tofu"), .{});
        try std.testing.expect(st.permissions.toMode() & 0o111 != 0);
        const lic = try fx.tmp.dir.statFile(io, try fx.toolPath(&buf, "/LICENSE"), .{});
        try std.testing.expect(lic.permissions.toMode() & 0o111 == 0);
    }
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, try fx.toolPath(&buf, "/stale"), .{}));
    try std.testing.expectEqual(@as(usize, 1), try fx.toolsDirEntryCount());
}

test "ensureRequested refuses to extract a CAS blob that does not match its pinned sha256" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tgz = try archive_mod.buildArchive(gpa, .tar_gz, &.{.{ .name = "bin/tool", .data = "good", .mode = 0o755 }});
    defer gpa.free(tgz);
    var fx: ExternalFixture = undefined;
    try fx.init(tgz, ".tar.gz");
    defer fx.deinit();

    const evil = try archive_mod.buildArchive(gpa, .tar_gz, &.{.{ .name = "bin/tool", .data = "evil", .mode = 0o755 }});
    defer gpa.free(evil);
    var blob_buf: [128]u8 = undefined;
    const blob_rel = try std.fmt.bufPrint(&blob_buf, ".sindri/cas/blobs/{s}", .{&fx.hex});
    try fx.tmp.dir.writeFile(io, .{ .sub_path = blob_rel, .data = evil });

    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.HashMismatch, fx.ensure(&diag));
    try std.testing.expect(std.mem.find(u8, diag.get().?, "does not match its pinned sha256") != null);
    try std.testing.expectEqual(@as(usize, 0), try fx.toolsDirEntryCount());
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, blob_rel, .{}));
}

test "ensureRequested rejects an archive escaping its tool dir and leaves nothing behind" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const tzst = try archive_mod.buildArchive(gpa, .tar_zst, &.{
        .{ .name = "bin/tool", .data = "ok", .mode = 0o755 },
        .{ .name = "bin/../../../../evil", .data = "pwned" },
    });
    defer gpa.free(tzst);
    var fx: ExternalFixture = undefined;
    try fx.init(tzst, ".tar.zst");
    defer fx.deinit();

    var diag = Diagnostic.init(gpa);
    defer diag.deinit();
    try std.testing.expectError(error.ToolExtractionFailed, fx.ensure(&diag));
    try std.testing.expect(std.mem.find(u8, diag.get().?, "'bin/../../../../evil'") != null);
    try std.testing.expect(std.mem.find(u8, diag.get().?, "ArchiveEntryPathUnsafe") != null);
    try std.testing.expectEqual(@as(usize, 0), try fx.toolsDirEntryCount());
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, "evil", .{}));
    try std.testing.expectError(error.FileNotFound, fx.tmp.dir.statFile(io, ".sindri/evil", .{}));
}
