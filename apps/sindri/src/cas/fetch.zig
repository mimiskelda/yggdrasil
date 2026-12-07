const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const digest_mod = @import("digest.zig");
const local_cas = @import("local_cas.zig");
const merkle = @import("merkle.zig");
const workspace_mod = @import("../loader/workspace.zig");
const curl = @import("curl").c;
const grpc = @import("../remote/grpc.zig");
const curl_pool = @import("../remote/curl_pool.zig");

pub const Digest = digest_mod.Digest;
pub const LocalCas = local_cas.LocalCas;
pub const HttpArchiveSpec = workspace_mod.HttpArchiveSpec;
pub const GitRepoSpec = workspace_mod.GitRepoSpec;
pub const ExternalSpec = workspace_mod.ExternalSpec;

pub const FetchResult = struct {
    digest: Digest,
    cache_hit: bool,
};

pub const FetchStats = struct {
    http_requests: usize = 0,
    git_invocations: usize = 0,
    cache_hits: usize = 0,
};

pub const download_attempts = 3;

pub const Limits = struct {
    connect_timeout_ms: u32 = 10_000,
    low_speed_bytes_per_s: u32 = 1024,
    low_speed_time_s: u32 = 30,
};

pub const Failure = struct {
    kind: Kind = .none,
    bytes: u64 = 0,
    attempts: usize = 0,
    limits: Limits = .{},
    curl_code: c_int = 0,

    pub const Kind = enum { none, connect_timeout, stalled, transport };

    pub fn format(self: Failure, w: *Io.Writer) Io.Writer.Error!void {
        switch (self.kind) {
            .none => return,
            .connect_timeout => try w.print(" (no connection: the TCP connect and TLS handshake did not finish within {d} ms", .{self.limits.connect_timeout_ms}),
            .stalled => try w.print(" (the server stalled: under {d} bytes/s for {d} s after {d} bytes received", .{ self.limits.low_speed_bytes_per_s, self.limits.low_speed_time_s, self.bytes }),
            .transport => try w.print(" (curl {d}: {s}; {d} bytes received", .{ self.curl_code, std.mem.span(curl.curl_easy_strerror(@intCast(self.curl_code))), self.bytes }),
        }
        if (self.attempts > 0) try w.print("; {d} attempt{s}", .{ self.attempts, if (self.attempts == 1) "" else "s" });
        try w.writeByte(')');
    }
};

pub const Fetcher = struct {
    io: Io,
    allocator: Allocator,
    cas: *LocalCas,
    stats: FetchStats = .{},
    diag_writer: ?*Io.Writer = null,
    retry_delay: Io.Duration = .fromMilliseconds(500),
    limits: Limits = .{},
    last_failure: Failure = .{},
    mismatch_actual: ?[32]u8 = null,

    pub fn init(io: Io, allocator: Allocator, cas: *LocalCas) Fetcher {
        return .{
            .io = io,
            .allocator = allocator,
            .cas = cas,
        };
    }

    pub fn fetchExternal(self: *Fetcher, spec: ExternalSpec) !FetchResult {
        return switch (spec) {
            .http_archive => |h| self.fetchHttpArchive(h),
            .git_repo => |g| self.fetchGitRepo(g),
        };
    }

    pub fn fetchHttpArchive(self: *Fetcher, spec: HttpArchiveSpec) !FetchResult {
        const expected_hash = try Digest.parseHexHash(spec.sha256);

        if (self.cas.statHash(self.io, expected_hash)) |existing| {
            self.stats.cache_hits += 1;
            return .{ .digest = existing, .cache_hit = true };
        }

        var tmp_name_buf: [64]u8 = undefined;
        const tmp_name = LocalCas.nextTempName("http", &tmp_name_buf);

        var cleanup_tmp = true;
        defer if (cleanup_tmp) self.cas.tmp_dir.deleteFile(self.io, tmp_name) catch {};

        const actual = try self.downloadRetrying(spec.url, tmp_name);
        if (!Digest.hashEql(actual.hash, expected_hash)) {
            self.mismatch_actual = actual.hash;
            self.reportHashMismatch(spec.name, expected_hash, actual.hash);
            return error.HashMismatch;
        }

        try self.cas.commitTempFile(self.io, tmp_name, actual);
        cleanup_tmp = false;

        return .{ .digest = actual, .cache_hit = false };
    }

    pub fn fetchUnpinned(self: *Fetcher, url: []const u8) !Digest {
        var tmp_name_buf: [64]u8 = undefined;
        const tmp_name = LocalCas.nextTempName("http", &tmp_name_buf);
        var cleanup_tmp = true;
        defer if (cleanup_tmp) self.cas.tmp_dir.deleteFile(self.io, tmp_name) catch {};
        const actual = try self.downloadRetrying(url, tmp_name);
        try self.cas.commitTempFile(self.io, tmp_name, actual);
        cleanup_tmp = false;
        return actual;
    }

    pub const Pinned = struct {
        digest: Digest,
        file: Io.File,
    };

    pub fn fetchSha512(self: *Fetcher, url: []const u8, expected: [64]u8) !Pinned {
        return self.fetchPinned(url, std.crypto.hash.sha2.Sha512, expected);
    }

    pub fn fetchPinned(self: *Fetcher, url: []const u8, comptime Hash: type, expected: [Hash.digest_length]u8) !Pinned {
        var tmp_name_buf: [64]u8 = undefined;
        const tmp_name = LocalCas.nextTempName("http", &tmp_name_buf);
        const tmp_file = try self.cas.tmp_dir.createFile(self.io, tmp_name, .{ .truncate = true });
        var cleanup_tmp = true;
        defer if (cleanup_tmp) self.cas.tmp_dir.deleteFile(self.io, tmp_name) catch {};
        const got = try self.download(url, tmp_file, Hash);
        if (!std.mem.eql(u8, &got.pin, &expected)) return error.HashMismatch;
        const file = try self.cas.tmp_dir.openFile(self.io, tmp_name, .{});
        errdefer file.close(self.io);
        const hex = got.digest.toHex();
        try Io.Dir.rename(self.cas.tmp_dir, tmp_name, self.cas.blobs_dir, &hex, self.io);
        cleanup_tmp = false;
        return .{ .digest = got.digest, .file = file };
    }

    pub const Response = struct {
        status: u16,
        body: []u8,
    };

    pub fn fetchResponse(self: *Fetcher, url: []const u8, max_bytes: u64) !Response {
        var attempt: usize = 1;
        while (true) : (attempt += 1) {
            var body: Io.Writer.Allocating = .init(self.allocator);
            defer body.deinit();
            if (self.transfer(url, &body.writer, .{ .any_status = true, .max_bytes = max_bytes })) |status| {
                return .{ .status = std.math.cast(u16, status) orelse 0, .body = try body.toOwnedSlice() };
            } else |err| switch (err) {
                error.FetchStalled, error.FetchFailed => {
                    self.last_failure.attempts = attempt;
                    if (attempt == download_attempts) return err;
                    try self.io.sleep(.{ .nanoseconds = self.retry_delay.nanoseconds * @as(i96, @intCast(attempt)) }, .awake);
                },
                error.WriteFailed => return error.OutOfMemory,
                else => return err,
            }
        }
    }

    fn downloadRetrying(self: *Fetcher, url: []const u8, tmp_name: []const u8) !Digest {
        var attempt: usize = 1;
        while (true) : (attempt += 1) {
            const tmp_file = try self.cas.tmp_dir.createFile(self.io, tmp_name, .{ .truncate = true });
            if (self.download(url, tmp_file, Sha256)) |got| return got.digest else |err| {
                self.last_failure.attempts = attempt;
                if (attempt == download_attempts) return err;
                try self.io.sleep(.{ .nanoseconds = self.retry_delay.nanoseconds * @as(i96, @intCast(attempt)) }, .awake);
            }
        }
    }

    fn Downloaded(comptime Pin: type) type {
        return struct { digest: Digest, pin: [Pin.digest_length]u8 };
    }

    fn download(self: *Fetcher, url: []const u8, file: Io.File, comptime Pin: type) !Downloaded(Pin) {
        defer file.close(self.io);
        var write_buf: [64 * 1024]u8 = undefined;
        var file_writer = file.writer(self.io, &write_buf);
        var hashers: Hashers(Pin) = .{};
        const status = self.transfer(url, &file_writer.interface, .{ .observer = hashers.observer() }) catch |err| {
            if (err == error.WriteFailed) return file_writer.err orelse err;
            return err;
        };
        try file_writer.interface.flush();
        if (status < 200 or status >= 300) return error.HttpFailed;
        return hashers.finish();
    }

    fn Hashers(comptime Pin: type) type {
        return struct {
            sha256: Sha256 = .init(.{}),
            pin: if (Pin == Sha256) void else Pin = if (Pin == Sha256) {} else .init(.{}),
            bytes: u64 = 0,

            const Self = @This();

            fn observer(self: *Self) Observer {
                return .{ .ctx = self, .update = update };
            }

            fn update(ctx: *anyopaque, chunk: []const u8) void {
                const self: *Self = @ptrCast(@alignCast(ctx));
                self.sha256.update(chunk);
                if (Pin != Sha256) self.pin.update(chunk);
                self.bytes += chunk.len;
            }

            fn finish(self: *Self) Downloaded(Pin) {
                const hash = self.sha256.finalResult();
                return .{
                    .digest = .{ .hash = hash, .size_bytes = self.bytes },
                    .pin = if (Pin == Sha256) hash else self.pin.finalResult(),
                };
            }
        };
    }

    const Observer = struct {
        ctx: *anyopaque,
        update: *const fn (ctx: *anyopaque, chunk: []const u8) void,
    };

    const TransferOptions = struct {
        any_status: bool = false,
        max_bytes: ?u64 = null,
        observer: ?Observer = null,
    };

    fn transfer(self: *Fetcher, url: []const u8, writer: *Io.Writer, opts: TransferOptions) !c_long {
        self.stats.http_requests += 1;
        self.last_failure = .{ .limits = self.limits };

        try grpc.ensureCurlGlobalInit();
        const url_z = try self.allocator.dupeSentinel(u8, url, 0);
        defer self.allocator.free(url_z);
        const easy = curl_pool.shared.acquire() orelse return error.CurlInitFailed;
        defer curl_pool.shared.release(easy);

        var sink: Sink = .{ .easy = easy, .writer = writer, .any_status = opts.any_status, .max_bytes = opts.max_bytes, .observer = opts.observer };
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_URL, url_z.ptr);
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_USERAGENT, "sindri-fetch/0.1");
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_FOLLOWLOCATION, @as(c_long, 1));
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_MAXREDIRS, @as(c_long, 10));
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_HTTP_VERSION, @as(c_long, @intCast(curl.CURL_HTTP_VERSION_2TLS)));
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_NOSIGNAL, @as(c_long, 1));
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_CONNECTTIMEOUT_MS, @as(c_long, self.limits.connect_timeout_ms));
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_LOW_SPEED_LIMIT, @as(c_long, self.limits.low_speed_bytes_per_s));
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_LOW_SPEED_TIME, @as(c_long, self.limits.low_speed_time_s));
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_WRITEFUNCTION, &Sink.write);
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_WRITEDATA, &sink);
        if (grpc.systemCaBundle()) |path| _ = curl.curl_easy_setopt(easy, curl.CURLOPT_CAINFO, path.ptr);

        const rc = curl.curl_easy_perform(easy);
        if (sink.err) |err| return err;
        self.last_failure.bytes = sink.bytes;
        switch (rc) {
            curl.CURLE_OK => {},
            curl.CURLE_OPERATION_TIMEDOUT => {
                self.last_failure.kind = if (connected(easy)) .stalled else .connect_timeout;
                return error.FetchStalled;
            },
            else => {
                self.last_failure.kind = .transport;
                self.last_failure.curl_code = @intCast(rc);
                return error.FetchFailed;
            },
        }

        var status: c_long = 0;
        _ = curl.curl_easy_getinfo(easy, curl.CURLINFO_RESPONSE_CODE, &status);
        return status;
    }

    fn connected(easy: *curl.CURL) bool {
        var request_bytes: c_long = 0;
        _ = curl.curl_easy_getinfo(easy, curl.CURLINFO_REQUEST_SIZE, &request_bytes);
        if (request_bytes > 0) return true;
        var connect_us: curl.curl_off_t = 0;
        _ = curl.curl_easy_getinfo(easy, curl.CURLINFO_CONNECT_TIME_T, &connect_us);
        if (connect_us == 0) return false;
        var scheme: [*c]const u8 = null;
        _ = curl.curl_easy_getinfo(easy, curl.CURLINFO_SCHEME, &scheme);
        if (scheme == null or !std.ascii.eqlIgnoreCase(std.mem.span(scheme), "https")) return true;
        var app_connect_us: curl.curl_off_t = 0;
        _ = curl.curl_easy_getinfo(easy, curl.CURLINFO_APPCONNECT_TIME_T, &app_connect_us);
        return app_connect_us != 0;
    }

    const Sink = struct {
        easy: *curl.CURL,
        writer: *Io.Writer,
        any_status: bool = false,
        max_bytes: ?u64 = null,
        observer: ?Observer = null,
        bytes: u64 = 0,
        err: ?anyerror = null,

        fn write(ptr: [*c]const u8, size: usize, nmemb: usize, userdata: ?*anyopaque) callconv(.c) usize {
            const sink: *Sink = @ptrCast(@alignCast(userdata orelse return 0));
            const total = size * nmemb;
            var status: c_long = 0;
            _ = curl.curl_easy_getinfo(sink.easy, curl.CURLINFO_RESPONSE_CODE, &status);
            if (!sink.any_status and (status < 200 or status >= 300)) return total;
            if (sink.max_bytes) |max| if (sink.bytes + total > max) {
                sink.err = error.ResponseTooLarge;
                return 0;
            };
            sink.writer.writeAll(ptr[0..total]) catch |err| {
                sink.err = err;
                return 0;
            };
            if (sink.observer) |o| o.update(o.ctx, ptr[0..total]);
            sink.bytes += total;
            return total;
        }
    };

    pub fn fetchGitRepo(self: *Fetcher, spec: GitRepoSpec) !FetchResult {
        const expected_hash = try Digest.parseHexHash(spec.tree_sha256);

        if (self.cas.statHash(self.io, expected_hash)) |existing| {
            self.stats.cache_hits += 1;
            return .{ .digest = existing, .cache_hit = true };
        }

        var tmp_name_buf: [64]u8 = undefined;
        const tmp_name = LocalCas.nextTempName("git", &tmp_name_buf);

        try self.cas.tmp_dir.createDirPath(self.io, tmp_name);
        defer self.cas.tmp_dir.deleteTree(self.io, tmp_name) catch {};

        const checkout_abs = try Io.Dir.path.join(self.allocator, &.{
            self.cas.store_path,
            "cas",
            "tmp",
            tmp_name,
        });
        defer self.allocator.free(checkout_abs);

        try self.runGitCheckout(spec.url, spec.rev, checkout_abs);

        var checkout_dir = try self.cas.tmp_dir.openDir(self.io, tmp_name, .{ .iterate = true });
        defer checkout_dir.close(self.io);

        const actual = try merkle.hashDirectory(self.io, self.allocator, checkout_dir, .{
            .exclude_git = true,
        });

        if (!Digest.hashEql(actual.hash, expected_hash)) {
            self.reportHashMismatch(spec.name, expected_hash, actual.hash);
            return error.HashMismatch;
        }

        const ingested = try merkle.ingestDirectory(self.io, self.allocator, self.cas, checkout_dir, .{
            .exclude_git = true,
        });
        std.debug.assert(ingested.eql(actual));

        return .{ .digest = ingested, .cache_hit = false };
    }

    fn runGitCheckout(self: *Fetcher, url: []const u8, rev: []const u8, dest_abs: []const u8) !void {
        try self.runGit(&.{ "git", "-C", dest_abs, "init", "-q" });
        try self.runGit(&.{ "git", "-C", dest_abs, "remote", "add", "origin", url });

        const shallow_ok = self.tryRunGit(&.{
            "git", "-C", dest_abs, "fetch", "--depth", "1", "origin", rev,
        }) catch false;

        if (shallow_ok) {
            try self.runGit(&.{ "git", "-C", dest_abs, "checkout", "-q", "FETCH_HEAD" });
        } else {
            try self.runGit(&.{ "git", "-C", dest_abs, "fetch", "-q", "origin" });
            try self.runGit(&.{ "git", "-C", dest_abs, "checkout", "-q", rev });
        }
    }

    fn tryRunGit(self: *Fetcher, argv: []const []const u8) !bool {
        self.stats.git_invocations += 1;
        const result = try std.process.run(self.allocator, self.io, .{
            .argv = argv,
        });
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        return result.term.success();
    }

    fn runGit(self: *Fetcher, argv: []const []const u8) !void {
        const ok = try self.tryRunGit(argv);
        if (!ok) return error.GitCommandFailed;
    }

    fn reportHashMismatch(self: *Fetcher, name: []const u8, expected: [32]u8, actual: [32]u8) void {
        const exp_hex = Digest.hashToHex(expected);
        const act_hex = Digest.hashToHex(actual);

        if (self.diag_writer) |w| {
            w.print(
                "hash mismatch for external '{s}':\n  expected: {s}\n  actual:   {s}\n",
                .{ name, exp_hex[0..], act_hex[0..] },
            ) catch {};
            w.flush() catch {};
            return;
        }

        var buf: [512]u8 = undefined;
        const locked = self.io.lockStderr(&buf, null) catch return;
        defer self.io.unlockStderr();
        locked.file_writer.interface.print(
            "hash mismatch for external '{s}':\n  expected: {s}\n  actual:   {s}\n",
            .{ name, exp_hex[0..], act_hex[0..] },
        ) catch {};
    }
};

fn runCmdChecked(gpa: Allocator, io: Io, argv: []const []const u8) ![]u8 {
    const res = try std.process.run(gpa, io, .{ .argv = argv });
    defer gpa.free(res.stderr);
    if (!res.term.success()) {
        gpa.free(res.stdout);
        return error.GitCommandFailed;
    }
    return res.stdout;
}

const GitFixture = struct {
    tmp: std.testing.TmpDir,
    bare_url: []u8,
    rev: []u8,
    expected_tree_digest: Digest,
    gpa: Allocator,

    fn create(gpa: Allocator, io: Io) !GitFixture {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();

        try tmp.dir.createDirPath(io, "work/pkg");
        try tmp.dir.createDirPath(io, "bare.git");

        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);

        const work_dir = try Io.Dir.path.join(gpa, &.{ root, "work" });
        defer gpa.free(work_dir);

        const bare_dir = try Io.Dir.path.join(gpa, &.{ root, "bare.git" });
        defer gpa.free(bare_dir);

        try tmp.dir.writeFile(io, .{
            .sub_path = "work/BUILD.kdl",
            .data = "zig_library \"ext\" {\n    srcs \"pkg/ext.zig\"\n}\n",
        });
        try tmp.dir.writeFile(io, .{
            .sub_path = "work/pkg/ext.zig",
            .data = "pub fn answer() u32 { return 42; }\n",
        });

        var work_handle = try tmp.dir.openDir(io, "work", .{ .iterate = true });
        defer work_handle.close(io);
        const expected_digest = try merkle.hashDirectory(io, gpa, work_handle, .{
            .exclude_git = true,
        });

        gpa.free(try runCmdChecked(gpa, io, &.{ "git", "-C", bare_dir, "init", "--bare", "-q" }));
        gpa.free(try runCmdChecked(gpa, io, &.{ "git", "-C", work_dir, "init", "-q" }));
        gpa.free(try runCmdChecked(gpa, io, &.{ "git", "-C", work_dir, "config", "user.email", "test@sindri.local" }));
        gpa.free(try runCmdChecked(gpa, io, &.{ "git", "-C", work_dir, "config", "user.name", "Sindri Test" }));
        gpa.free(try runCmdChecked(gpa, io, &.{ "git", "-C", work_dir, "config", "commit.gpgsign", "false" }));
        gpa.free(try runCmdChecked(gpa, io, &.{ "git", "-C", work_dir, "add", "." }));
        gpa.free(try runCmdChecked(gpa, io, &.{ "git", "-C", work_dir, "commit", "-q", "-m", "initial" }));
        gpa.free(try runCmdChecked(gpa, io, &.{ "git", "-C", work_dir, "remote", "add", "origin", bare_dir }));
        gpa.free(try runCmdChecked(gpa, io, &.{ "git", "-C", work_dir, "push", "-q", "origin", "HEAD:refs/heads/main" }));

        const rev_raw = try runCmdChecked(gpa, io, &.{ "git", "-C", work_dir, "rev-parse", "HEAD" });
        defer gpa.free(rev_raw);
        const rev = try gpa.dupe(u8, std.mem.trim(u8, rev_raw, " \t\r\n"));
        errdefer gpa.free(rev);

        const bare_url = try std.fmt.allocPrint(gpa, "file://{s}", .{bare_dir});
        errdefer gpa.free(bare_url);

        return .{
            .tmp = tmp,
            .bare_url = bare_url,
            .rev = rev,
            .expected_tree_digest = expected_digest,
            .gpa = gpa,
        };
    }

    fn deinit(self: *GitFixture) void {
        self.gpa.free(self.bare_url);
        self.gpa.free(self.rev);
        self.tmp.cleanup();
    }
};

test "Fetcher git_repo ingests into LocalCas and skips git on cache hit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try GitFixture.create(gpa, io);
    defer fixture.deinit();

    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_root);

    var cas = try LocalCas.init(io, gpa, ws_root);
    defer cas.deinit(io);

    const expected_hex = fixture.expected_tree_digest.toHex();

    const ws_kdl = try std.fmt.allocPrint(gpa,
        \\workspace "fetch-test"
        \\external {{
        \\    git_repo "some_lib" {{
        \\        url "{s}"
        \\        rev "{s}"
        \\        tree_sha256 "{s}"
        \\    }}
        \\}}
    , .{ fixture.bare_url, fixture.rev, expected_hex[0..] });
    defer gpa.free(ws_kdl);

    var ws = try workspace_mod.parse(gpa, ws_kdl);
    defer ws.deinit();

    const spec = ws.findExternal("some_lib").?;

    var fetcher = Fetcher.init(io, gpa, &cas);

    const first = try fetcher.fetchExternal(spec);
    try std.testing.expect(!first.cache_hit);
    try std.testing.expect(first.digest.eql(fixture.expected_tree_digest));
    try std.testing.expect(cas.contains(io, first.digest));
    try std.testing.expect(fetcher.stats.git_invocations > 0);
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    const root_bytes = try cas.getBytes(io, gpa, first.digest);
    defer gpa.free(root_bytes);
    const root_node = try merkle.deserializeDirectoryNode(gpa, root_bytes);
    defer gpa.free(root_node.files);
    defer gpa.free(root_node.directories);

    try std.testing.expectEqual(@as(usize, 1), root_node.files.len);
    try std.testing.expectEqualStrings("BUILD.kdl", root_node.files[0].name);
    try std.testing.expectEqual(@as(usize, 1), root_node.directories.len);
    try std.testing.expectEqualStrings("pkg", root_node.directories[0].name);

    const git_before = fetcher.stats.git_invocations;
    const second = try fetcher.fetchExternal(spec);
    try std.testing.expect(second.cache_hit);
    try std.testing.expect(second.digest.eql(first.digest));
    try std.testing.expectEqual(git_before, fetcher.stats.git_invocations);
    try std.testing.expectEqual(@as(usize, 1), fetcher.stats.cache_hits);
}

test "Fetcher git_repo fails with HashMismatch on tampered tree_sha256 and leaves CAS untouched" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try GitFixture.create(gpa, io);
    defer fixture.deinit();

    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_root);

    var cas = try LocalCas.init(io, gpa, ws_root);
    defer cas.deinit(io);

    var diag_out: Io.Writer.Allocating = .init(gpa);
    defer diag_out.deinit();

    var fetcher = Fetcher.init(io, gpa, &cas);
    fetcher.diag_writer = &diag_out.writer;

    const tampered_hex = "0000000000000000000000000000000000000000000000000000000000000000";
    try std.testing.expectError(
        error.HashMismatch,
        fetcher.fetchGitRepo(.{
            .name = "some_lib",
            .url = fixture.bare_url,
            .rev = fixture.rev,
            .tree_sha256 = tampered_hex,
        }),
    );

    try std.testing.expectEqual(@as(usize, 0), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    const diag = diag_out.written();
    const actual_hex = fixture.expected_tree_digest.toHex();
    try std.testing.expect(std.mem.indexOf(u8, diag, tampered_hex) != null);
    try std.testing.expect(std.mem.indexOf(u8, diag, &actual_hex) != null);
}

const LocalHttpFixture = struct {
    server: Io.net.Server,
    payload: []const u8,
    request_count: std.atomic.Value(usize),
    io: Io,
    failing_requests: usize = 0,
    stall_after: ?usize = null,

    fn serveMany(self: *LocalHttpFixture, n: usize) void {
        for (0..n) |_| self.serveOne();
    }

    fn serveOne(self: *LocalHttpFixture) void {
        var stream = self.server.accept(self.io) catch return;
        defer stream.close(self.io);

        const index = self.request_count.fetchAdd(1, .monotonic);

        var recv_buf: [4096]u8 = undefined;
        var send_buf: [4096]u8 = undefined;
        var net_reader = stream.reader(self.io, &recv_buf);
        var net_writer = stream.writer(self.io, &send_buf);

        var http_server = std.http.Server.init(&net_reader.interface, &net_writer.interface);
        var req = http_server.receiveHead() catch return;
        if (index < self.failing_requests) {
            req.respond("try later", .{ .status = .service_unavailable, .keep_alive = false }) catch {};
            return;
        }
        if (self.stall_after) |n| {
            const w = &net_writer.interface;
            w.print("HTTP/1.1 200 OK\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n", .{self.payload.len}) catch return;
            w.writeAll(self.payload[0..n]) catch return;
            w.flush() catch return;
            _ = net_reader.interface.discardRemaining() catch {};
            return;
        }
        req.respond(self.payload, .{
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "application/octet-stream" },
            },
        }) catch return;
    }
};

test "Fetcher http_archive downloads, verifies sha256, caches, and rejects tampered sha256" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const archive_bytes = "sindri-fake-tar-archive-payload-v1";
    const expected_digest = Digest.fromBytes(archive_bytes);
    const expected_hex = expected_digest.toHex();

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    var http_fixture: LocalHttpFixture = .{
        .server = server,
        .payload = archive_bytes,
        .request_count = .init(0),
        .io = io,
    };

    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/toolchain.tar.xz", .{port});
    defer gpa.free(url);

    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_root);

    var cas = try LocalCas.init(io, gpa, ws_root);
    defer cas.deinit(io);

    var diag_out: Io.Writer.Allocating = .init(gpa);
    defer diag_out.deinit();

    var fetcher = Fetcher.init(io, gpa, &cas);
    fetcher.diag_writer = &diag_out.writer;

    {
        var server_thread = try std.Thread.spawn(.{}, LocalHttpFixture.serveOne, .{&http_fixture});
        defer server_thread.join();

        try std.testing.expectError(
            error.HashMismatch,
            fetcher.fetchHttpArchive(.{
                .name = "zig_toolchain",
                .url = url,
                .sha256 = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
            }),
        );
    }
    try std.testing.expectEqual(@as(usize, 1), http_fixture.request_count.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    const first = blk: {
        var server_thread = try std.Thread.spawn(.{}, LocalHttpFixture.serveOne, .{&http_fixture});
        defer server_thread.join();

        break :blk try fetcher.fetchHttpArchive(.{
            .name = "zig_toolchain",
            .url = url,
            .sha256 = &expected_hex,
        });
    };
    try std.testing.expect(!first.cache_hit);
    try std.testing.expect(first.digest.eql(expected_digest));
    try std.testing.expectEqual(@as(usize, 2), http_fixture.request_count.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    const stored = try cas.getBytes(io, gpa, first.digest);
    defer gpa.free(stored);
    try std.testing.expectEqualStrings(archive_bytes, stored);

    const second = try fetcher.fetchHttpArchive(.{
        .name = "zig_toolchain",
        .url = url,
        .sha256 = &expected_hex,
    });
    try std.testing.expect(second.cache_hit);
    try std.testing.expect(second.digest.eql(first.digest));
    try std.testing.expectEqual(@as(usize, 2), http_fixture.request_count.load(.monotonic));
}

test "Fetcher http_archive tries a failed download again, and gives up after download_attempts" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const archive_bytes = "sindri-fake-tar-archive-payload-v2";
    const expected_hex = Digest.fromBytes(archive_bytes).toHex();

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var http_fixture: LocalHttpFixture = .{ .server = server, .payload = archive_bytes, .request_count = .init(0), .io = io };
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/toolchain.tar.xz", .{server.socket.address.getPort()});
    defer gpa.free(url);

    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_root);
    var cas = try LocalCas.init(io, gpa, ws_root);
    defer cas.deinit(io);
    var fetcher = Fetcher.init(io, gpa, &cas);
    fetcher.retry_delay = .zero;

    http_fixture.failing_requests = download_attempts;
    {
        const t = try std.Thread.spawn(.{}, LocalHttpFixture.serveMany, .{ &http_fixture, download_attempts });
        defer t.join();
        try std.testing.expectError(error.HttpFailed, fetcher.fetchHttpArchive(.{ .name = "zig_toolchain", .url = url, .sha256 = &expected_hex }));
    }
    try std.testing.expectEqual(download_attempts, http_fixture.request_count.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    http_fixture.request_count.store(0, .monotonic);
    http_fixture.failing_requests = download_attempts - 1;
    const fetched = blk: {
        const t = try std.Thread.spawn(.{}, LocalHttpFixture.serveMany, .{ &http_fixture, download_attempts });
        defer t.join();
        break :blk try fetcher.fetchHttpArchive(.{ .name = "zig_toolchain", .url = url, .sha256 = &expected_hex });
    };
    try std.testing.expect(!fetched.cache_hit);
    try std.testing.expectEqual(download_attempts, http_fixture.request_count.load(.monotonic));
    const stored = try cas.getBytes(io, gpa, fetched.digest);
    defer gpa.free(stored);
    try std.testing.expectEqualStrings(archive_bytes, stored);
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));
}

test "Fetcher http_archive fails a stalled download as FetchStalled, retries it, and reports the bytes received" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const archive_bytes = "sindri-fake-tar-archive-payload-that-stalls-halfway";
    const expected_hex = Digest.fromBytes(archive_bytes).toHex();
    const sent = 20;

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var http_fixture: LocalHttpFixture = .{ .server = server, .payload = archive_bytes, .request_count = .init(0), .io = io, .stall_after = sent };
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/toolchain.tar.xz", .{server.socket.address.getPort()});
    defer gpa.free(url);

    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_root);
    var cas = try LocalCas.init(io, gpa, ws_root);
    defer cas.deinit(io);
    var fetcher = Fetcher.init(io, gpa, &cas);
    fetcher.retry_delay = .zero;
    fetcher.limits = .{ .low_speed_bytes_per_s = 1, .low_speed_time_s = 1 };

    {
        const t = try std.Thread.spawn(.{}, LocalHttpFixture.serveMany, .{ &http_fixture, download_attempts });
        defer t.join();
        try std.testing.expectError(error.FetchStalled, fetcher.fetchHttpArchive(.{ .name = "zig_toolchain", .url = url, .sha256 = &expected_hex }));
    }
    try std.testing.expectEqual(download_attempts, http_fixture.request_count.load(.monotonic));
    try std.testing.expectEqual(Failure.Kind.stalled, fetcher.last_failure.kind);
    try std.testing.expectEqual(@as(u64, sent), fetcher.last_failure.bytes);
    try std.testing.expectEqual(@as(usize, 0), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        " (the server stalled: under 1 bytes/s for 1 s after 20 bytes received; 3 attempts)",
        try std.fmt.bufPrint(&buf, "{f}", .{fetcher.last_failure}),
    );
}

test "Fetcher http_archive fails a TLS handshake that never finishes as FetchStalled" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const expected_hex = Digest.fromBytes("unused").toHex();

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(gpa, "https://127.0.0.1:{d}/toolchain.tar.xz", .{server.socket.address.getPort()});
    defer gpa.free(url);

    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_root);
    var cas = try LocalCas.init(io, gpa, ws_root);
    defer cas.deinit(io);
    var fetcher = Fetcher.init(io, gpa, &cas);
    fetcher.retry_delay = .zero;
    fetcher.limits.connect_timeout_ms = 200;

    try std.testing.expectError(error.FetchStalled, fetcher.fetchHttpArchive(.{ .name = "zig_toolchain", .url = url, .sha256 = &expected_hex }));
    try std.testing.expectEqual(Failure.Kind.connect_timeout, fetcher.last_failure.kind);
    try std.testing.expectEqual(@as(usize, download_attempts), fetcher.last_failure.attempts);
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));
}

test "Fetcher reports a stall on a reused connection as a stall, not a connect timeout" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/pkg.tgz", .{server.socket.address.getPort()});
    defer gpa.free(url);
    var stub: curl_pool.KeepAliveStub = .{ .server = server, .io = io, .body = "package-bytes", .requests = 2, .stall_from = 1 };
    try stub.start();
    errdefer stub.abort();

    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_root);
    var cas = try LocalCas.init(io, gpa, ws_root);
    defer cas.deinit(io);
    var fetcher = Fetcher.init(io, gpa, &cas);
    fetcher.limits = .{ .low_speed_bytes_per_s = 1, .low_speed_time_s = 1 };

    const got = try fetcher.download(url, try cas.tmp_dir.createFile(io, "first", .{}), Sha256);
    try std.testing.expect(got.digest.eql(Digest.fromBytes("package-bytes")));
    var read_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("package-bytes", try cas.tmp_dir.readFile(io, "first", &read_buf));
    try std.testing.expectError(error.FetchStalled, fetcher.download(url, try cas.tmp_dir.createFile(io, "second", .{}), Sha256));
    try std.testing.expectEqual(Failure.Kind.stalled, fetcher.last_failure.kind);
    curl_pool.shared.drain();
    stub.join();
}

test "Fetcher fetchPinned checks a sha256 or sha512 pin and stores the download under its sha256 digest" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const Sha512 = std.crypto.hash.sha2.Sha512;
    const payload = try gpa.alloc(u8, 300 * 1024 + 7);
    defer gpa.free(payload);
    for (payload, 0..) |*b, i| b.* = @truncate(i *% 2654435761);
    var pin256: [32]u8 = undefined;
    Sha256.hash(payload, &pin256, .{});
    var pin512: [64]u8 = undefined;
    Sha512.hash(payload, &pin512, .{});
    var wrong512 = pin512;
    wrong512[0] ^= 1;

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var http_fixture: LocalHttpFixture = .{ .server = server, .payload = payload, .request_count = .init(0), .io = io };
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/pkg.tgz", .{server.socket.address.getPort()});
    defer gpa.free(url);

    var ws_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer ws_tmp.cleanup();
    const ws_root = try ws_tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws_root);
    var cas = try LocalCas.init(io, gpa, ws_root);
    defer cas.deinit(io);
    var fetcher = Fetcher.init(io, gpa, &cas);

    const t = try std.Thread.spawn(.{}, LocalHttpFixture.serveMany, .{ &http_fixture, 3 });
    defer t.join();

    try std.testing.expectError(error.HashMismatch, fetcher.fetchSha512(url, wrong512));
    try std.testing.expectEqual(@as(usize, 0), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));

    const via512 = try fetcher.fetchSha512(url, pin512);
    defer via512.file.close(io);
    try std.testing.expect(via512.digest.eql(Digest.fromBytes(payload)));
    const stored = try cas.getBytes(io, gpa, via512.digest);
    defer gpa.free(stored);
    try std.testing.expectEqualSlices(u8, payload, stored);
    var read_buf: [4096]u8 = undefined;
    var reader = via512.file.reader(io, &read_buf);
    const opened = try reader.interface.allocRemaining(gpa, .unlimited);
    defer gpa.free(opened);
    try std.testing.expectEqualSlices(u8, payload, opened);

    const via256 = try fetcher.fetchPinned(url, Sha256, pin256);
    via256.file.close(io);
    try std.testing.expect(via256.digest.eql(via512.digest));
    try std.testing.expectEqual(@as(usize, 1), try cas.blobCount(io));
    try std.testing.expectEqual(@as(usize, 0), try cas.tmpCount(io));
}
