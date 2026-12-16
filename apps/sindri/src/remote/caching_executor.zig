const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const digest_mod = @import("../cas/digest.zig");
const local_cas = @import("../cas/local_cas.zig");
const action_cache = @import("../cas/action_cache.zig");
const executor_mod = @import("../engine/executor.zig");
const toolchains_mod = @import("../engine/toolchain_key.zig");
const action_key = @import("../ir/action_key.zig");
const cache_client = @import("cache_client.zig");
const curl_pool = @import("../http/curl_pool.zig");
const grpc = @import("grpc.zig");

const CasDigest = digest_mod.Digest;
const LocalCas = local_cas.LocalCas;
const ActionCache = action_cache.ActionCache;
const ActionResult = action_cache.ActionResult;
const Executor = executor_mod.Executor;
const ExecuteRequest = executor_mod.ExecuteRequest;
const CacheClient = cache_client.CacheClient;
const max_action_result_blobs = cache_client.max_action_result_blobs;

pub const rate_limit_pause_ns: i64 = 10 * std.time.ns_per_s;
pub const find_missing_calls_per_window: u8 = 16;
pub const find_missing_window_ns: i64 = 10 * std.time.ns_per_s;
pub const direct_upload_bytes: u64 = 64 * 1024;
pub const Platform = toolchains_mod.Platform;

pub const CallWindow = struct {
    pub const capacity = 64;

    max_calls: u8,
    period_ns: i64,
    times: [capacity]i64 = @splat(std.math.minInt(i64)),
    oldest: u8 = 0,

    pub fn take(self: *CallWindow, now_ns: i64, n: usize) bool {
        std.debug.assert(self.max_calls > 0 and self.max_calls <= capacity);
        if (n == 0) return true;
        if (n > self.max_calls) return false;
        const last_out = (self.oldest + n - 1) % self.max_calls;
        if (self.times[last_out] > now_ns - self.period_ns) return false;
        for (0..n) |i| self.times[(self.oldest + i) % self.max_calls] = now_ns;
        self.oldest = @intCast((self.oldest + n) % self.max_calls);
        return true;
    }
};

pub const cache_key_version = "1";
const cache_key_domain = "sindri-remote-cache-key\x00";

pub fn cacheKeyBlob(buf: []u8, local: CasDigest, platform: Platform) error{NoSpaceLeft}![]const u8 {
    const hex = local.toHex();
    return std.fmt.bufPrint(buf, cache_key_domain ++ "v" ++ cache_key_version ++ "\x00{s}\x00{s}\x00{s}", .{ platform.os, platform.arch, &hex });
}

pub fn cacheKey(local: CasDigest, platform: Platform) CasDigest {
    var buf: [256]u8 = undefined;
    return CasDigest.fromBytes(cacheKeyBlob(&buf, local, platform) catch unreachable);
}

pub const Config = struct {
    upload: bool = false,
    platform: Platform = .host,
    max_consecutive_failures: u32 = 3,
    max_upload_blob_bytes: ?u64 = null,
    warn_writer: ?*Io.Writer = null,
};

pub const Stats = struct {
    remote_hits: std.atomic.Value(usize) = .init(0),
    uploads: std.atomic.Value(usize) = .init(0),
};

pub const CachingExecutor = struct {
    client: *CacheClient,
    cas: *LocalCas,
    action_cache: *ActionCache,
    platform: Platform,
    max_consecutive_failures: u32,
    max_upload_blob_bytes: ?u64,
    warn_writer: ?*Io.Writer,
    upload_enabled: std.atomic.Value(bool),
    disabled: std.atomic.Value(bool) = .init(false),
    consecutive_failures: std.atomic.Value(u32) = .init(0),
    warned_failure: std.atomic.Value(bool) = .init(false),
    warned_denied: std.atomic.Value(bool) = .init(false),
    warned_oversize: std.atomic.Value(bool) = .init(false),
    warned_too_many: std.atomic.Value(bool) = .init(false),
    warned_rate_limited: std.atomic.Value(bool) = .init(false),
    paused_until: std.atomic.Value(i64) = .init(std.math.minInt(i64)),
    find_missing_mutex: Io.Mutex = .init,
    find_missing_window: CallWindow = .{ .max_calls = find_missing_calls_per_window, .period_ns = find_missing_window_ns },
    stats: Stats = .{},

    pub fn init(client: *CacheClient, cas: *LocalCas, ac: *ActionCache, config: Config) CachingExecutor {
        return .{
            .client = client,
            .cas = cas,
            .action_cache = ac,
            .platform = config.platform,
            .max_consecutive_failures = config.max_consecutive_failures,
            .max_upload_blob_bytes = config.max_upload_blob_bytes,
            .warn_writer = config.warn_writer,
            .upload_enabled = .init(config.upload),
        };
    }

    pub fn over(self: *CachingExecutor, inner: Executor) Layered {
        return .{ .cache = self, .inner = inner };
    }

    pub fn checkCache(self: *CachingExecutor, io: Io, allocator: Allocator, req: ExecuteRequest) !?ActionResult {
        if (self.disabled.load(.acquire) or self.paused(io)) return null;
        const key = cacheKey(req.action_digest, self.platform);

        var remote = (self.client.getActionResult(io, allocator, self.cas, key) catch |err| {
            self.noteFailure(io, "lookup", err);
            return null;
        }) orelse {
            self.noteSuccess();
            return null;
        };
        errdefer remote.deinit();
        self.noteSuccess();

        if (remote.exit_code != 0 or !action_cache.outputsMatch(req.action.outputs, remote.output_files)) {
            remote.deinit();
            return null;
        }

        const digests = try allocator.alloc(CasDigest, remote.output_files.len + 2);
        defer allocator.free(digests);
        for (remote.output_files, digests[0..remote.output_files.len]) |f, *d| d.* = f.digest;
        var n = remote.output_files.len;
        var empty_stream = false;
        for ([_]CasDigest{ remote.stdout_digest, remote.stderr_digest }) |d| {
            if (d.size_bytes == 0) {
                empty_stream = true;
            } else {
                digests[n] = d;
                n += 1;
            }
        }
        self.client.fetchIntoCas(io, allocator, self.cas, digests[0..n]) catch |err| switch (err) {
            error.RemoteBlobMissing, error.DownloadHashMismatch, error.InvalidRemoteDigest => {
                remote.deinit();
                return null;
            },
            error.OutOfMemory => return err,
            else => {
                self.noteFailure(io, "download", err);
                remote.deinit();
                return null;
            },
        };

        if (empty_stream) _ = try self.cas.putBytes(io, "");
        try self.action_cache.put(io, action_key.localActionKey(req.action, req.action_digest, .{ .os = self.platform.os, .arch = self.platform.arch }), &remote);
        _ = self.stats.remote_hits.fetchAdd(1, .monotonic);
        return remote;
    }

    pub fn fetchOutput(self: *CachingExecutor, io: Io, allocator: Allocator, key: CasDigest, path: []const u8) Allocator.Error!?CasDigest {
        if (self.disabled.load(.acquire) or self.paused(io)) return null;
        var remote = (self.client.getActionResult(io, allocator, self.cas, key) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                self.noteFailure(io, "lookup", err);
                return null;
            },
        }) orelse {
            self.noteSuccess();
            return null;
        };
        defer remote.deinit();
        if (remote.exit_code != 0 or !action_cache.outputsMatch(&.{path}, remote.output_files)) {
            self.noteSuccess();
            return null;
        }
        const digest = remote.output_files[0].digest;
        self.client.fetchIntoCas(io, allocator, self.cas, &.{digest}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.RemoteBlobMissing, error.DownloadHashMismatch, error.InvalidRemoteDigest => return null,
            else => {
                self.noteFailure(io, "download", err);
                return null;
            },
        };
        self.noteSuccess();
        return digest;
    }

    pub fn storeOutput(self: *CachingExecutor, io: Io, allocator: Allocator, key: CasDigest, path: []const u8, digest: CasDigest) void {
        if (!self.uploading(io)) return;
        const empty = CasDigest.empty;
        const files = [_]action_cache.OutputFile{.{ .path = path, .digest = digest }};
        var result: ActionResult = .{
            .arena = .init(allocator),
            .output_files = &files,
            .exit_code = 0,
            .stdout_digest = empty,
            .stderr_digest = empty,
        };
        defer result.arena.deinit();
        _ = self.uploadUnder(io, allocator, key, &result);
    }

    fn uploading(self: *const CachingExecutor, io: Io) bool {
        return self.upload_enabled.load(.acquire) and !self.disabled.load(.acquire) and !self.paused(io);
    }

    fn paused(self: *const CachingExecutor, io: Io) bool {
        return now(io) < self.paused_until.load(.acquire);
    }

    fn now(io: Io) i64 {
        return @intCast(Io.Timestamp.now(io, .awake).nanoseconds);
    }

    fn upload(self: *CachingExecutor, io: Io, allocator: Allocator, local_digest: CasDigest, result: *const ActionResult) void {
        if (self.uploadUnder(io, allocator, cacheKey(local_digest, self.platform), result)) {
            _ = self.stats.uploads.fetchAdd(1, .monotonic);
        }
    }

    fn uploadUnder(self: *CachingExecutor, io: Io, allocator: Allocator, key: CasDigest, result: *const ActionResult) bool {
        var sent = result.*;
        if (self.max_upload_blob_bytes) |limit| {
            for (result.output_files) |f| {
                if (f.digest.size_bytes > limit) {
                    self.noteOversize(f.path, f.digest.size_bytes, limit);
                    return false;
                }
            }
            if (sent.stdout_digest.size_bytes > limit) sent.stdout_digest = CasDigest.empty;
            if (sent.stderr_digest.size_bytes > limit) sent.stderr_digest = CasDigest.empty;
        }
        const too_many = cache_client.exceedsActionResultBlobs(allocator, &sent) catch return false;
        if (too_many) {
            self.noteTooManyBlobs();
            return false;
        }
        const digests = allocator.alloc(CasDigest, sent.output_files.len + 2) catch return false;
        defer allocator.free(digests);
        for (sent.output_files, digests[0..sent.output_files.len]) |f, *d| d.* = f.digest;
        var n = sent.output_files.len;
        for ([_]CasDigest{ sent.stdout_digest, sent.stderr_digest }) |d| {
            if (d.size_bytes == 0) continue;
            digests[n] = d;
            n += 1;
        }

        var total: u64 = 0;
        for (digests[0..n]) |d| total +|= d.size_bytes;
        const ask = total > direct_upload_bytes and self.takeFindMissing(io, cache_client.findMissingCalls(n));
        const uploaded = if (ask)
            self.client.uploadMissingBlobs(io, allocator, self.cas, &.{}, digests[0..n])
        else
            self.client.uploadAllBlobs(io, allocator, self.cas, digests[0..n]);
        uploaded catch |err| {
            self.noteUploadFailure(io, err);
            return false;
        };
        self.client.updateActionResult(allocator, key, &sent) catch |err| {
            self.noteUploadFailure(io, err);
            return false;
        };
        self.noteSuccess();
        return true;
    }

    fn takeFindMissing(self: *CachingExecutor, io: Io, calls: usize) bool {
        self.find_missing_mutex.lock(io) catch return false;
        defer self.find_missing_mutex.unlock(io);
        return self.find_missing_window.take(now(io), calls);
    }

    fn noteSuccess(self: *CachingExecutor) void {
        self.consecutive_failures.store(0, .release);
    }

    fn noteOversize(self: *CachingExecutor, path: []const u8, size: u64, limit: u64) void {
        if (self.warned_oversize.swap(true, .acq_rel)) return;
        self.warn("warning: remote cache upload skipped: {s} is {d} bytes, over the {d}-byte limit; such actions are not cached remotely\n", .{ path, size, limit });
    }

    fn noteTooManyBlobs(self: *CachingExecutor) void {
        if (self.warned_too_many.swap(true, .acq_rel)) return;
        self.warn("warning: remote cache upload skipped: an action's result references more than {d} blobs; such actions are not cached remotely\n", .{max_action_result_blobs});
    }

    fn noteUploadFailure(self: *CachingExecutor, io: Io, err: anyerror) void {
        if (err == error.RemoteBlobTooLarge) {
            if (self.warned_oversize.swap(true, .acq_rel)) return;
            return self.warn("warning: remote cache upload skipped: the cache refused an output as too large; such actions are not cached remotely\n", .{});
        }
        if (err != error.RemotePermissionDenied) return self.noteFailure(io, "upload", err);
        self.upload_enabled.store(false, .release);
        if (self.warned_denied.swap(true, .acq_rel)) return;
        self.warn("warning: the remote cache refused an upload (permission denied); not uploading for the rest of this build\n", .{});
    }

    fn noteFailure(self: *CachingExecutor, io: Io, what: []const u8, err: anyerror) void {
        if (err == error.RemoteRateLimited) {
            self.paused_until.store(now(io) + rate_limit_pause_ns, .release);
            if (self.warned_rate_limited.swap(true, .acq_rel)) return;
            return self.warn("warning: remote cache {s} rate limited; skipping the cache for {d} s at a time while it lasts\n", .{ what, @divExact(rate_limit_pause_ns, std.time.ns_per_s) });
        }
        const n = self.consecutive_failures.fetchAdd(1, .acq_rel) + 1;
        if (n >= self.max_consecutive_failures) self.disabled.store(true, .release);
        if (self.warned_failure.swap(true, .acq_rel)) return;
        self.warn("warning: remote cache {s} failed ({f}); building locally\n", .{ what, FailureReason.of(err) });
    }

    fn warn(self: *CachingExecutor, comptime fmt: []const u8, args: anytype) void {
        const w = self.warn_writer orelse return;
        var buf: [4096]u8 = undefined;
        if (std.fmt.bufPrint(&buf, fmt, args)) |line| w.writeAll(line) catch {} else |_| w.print(fmt, args) catch {};
        w.flush() catch {};
    }
};

pub const Layered = struct {
    cache: *CachingExecutor,
    inner: Executor,

    pub fn executor(self: *Layered) Executor {
        return .{
            .ptr = self,
            .vtable = &.{
                .execute = executeVtable,
                .check_cache = checkCacheVtable,
            },
        };
    }

    fn executeVtable(ptr: *anyopaque, io: Io, allocator: Allocator, req: ExecuteRequest) anyerror!ActionResult {
        const self: *Layered = @ptrCast(@alignCast(ptr));
        return self.execute(io, allocator, req);
    }

    fn checkCacheVtable(ptr: *anyopaque, io: Io, allocator: Allocator, req: ExecuteRequest) anyerror!?ActionResult {
        const self: *Layered = @ptrCast(@alignCast(ptr));
        return self.cache.checkCache(io, allocator, req);
    }

    pub fn execute(self: *Layered, io: Io, allocator: Allocator, req: ExecuteRequest) !ActionResult {
        const result = try self.inner.execute(io, allocator, req);
        if (result.exit_code == 0 and self.cache.uploading(io)) self.cache.upload(io, allocator, req.action_digest, &result);
        return result;
    }
};

pub const FailureReason = struct {
    err: anyerror,
    curl_failure: ?curl_pool.CurlFailure = null,
    oversize: ?grpc.Oversize = null,

    pub fn of(err: anyerror) FailureReason {
        const transport = err == error.CurlPerformFailed or err == error.RemoteHttpFailed;
        const last = curl_pool.last_curl_failure;
        return .{
            .err = err,
            .curl_failure = if (transport and last.code != 0) last else null,
            .oversize = if (err == error.ResponseTooLarge) grpc.last_oversize else null,
        };
    }

    pub fn format(self: FailureReason, w: *Io.Writer) Io.Writer.Error!void {
        try w.writeAll(@errorName(self.err));
        if (self.curl_failure) |*f| try w.print(": {f}", .{f});
        if (self.oversize) |*o| try w.print(": {f}", .{o});
    }
};

test "cacheKey differs across host platforms and key inputs, and is stable for the same ones" {
    const local = CasDigest.fromBytes("action");
    const linux: Platform = .{ .os = "linux", .arch = "x86_64" };
    const mac: Platform = .{ .os = "macos", .arch = "aarch64" };
    const linux_arm: Platform = .{ .os = "linux", .arch = "aarch64" };

    try std.testing.expect(!cacheKey(local, linux).eql(cacheKey(local, mac)));
    try std.testing.expect(!cacheKey(local, linux).eql(cacheKey(local, linux_arm)));
    try std.testing.expect(!cacheKey(local, linux).eql(cacheKey(CasDigest.fromBytes("other"), linux)));
    try std.testing.expect(cacheKey(local, linux).eql(cacheKey(local, linux)));
    try std.testing.expect(!cacheKey(local, linux).eql(local));

    const a: Platform = .{ .os = "linuxx", .arch = "86_64" };
    try std.testing.expect(!cacheKey(local, linux).eql(cacheKey(local, a)));
}

test "CallWindow allows max_calls in any period and refuses the rest without recording them" {
    const p = 10 * std.time.ns_per_s;
    var w: CallWindow = .{ .max_calls = 3, .period_ns = p };
    try std.testing.expect(w.take(0, 2));
    try std.testing.expect(w.take(5, 1));
    try std.testing.expect(!w.take(6, 1));
    try std.testing.expect(!w.take(p - 1, 1));
    try std.testing.expect(w.take(p, 1));
    try std.testing.expect(!w.take(p, 2));
    try std.testing.expect(w.take(p + 5, 2));
    try std.testing.expect(!w.take(2 * p + 4, 3));
    try std.testing.expect(w.take(2 * p + 5, 3));
    try std.testing.expect(!w.take(3 * p + 5, 4));
    try std.testing.expect(w.take(3 * p + 5, 0));
}

test "a failure warning names the CURLcode and libcurl's text only for a transport failure" {
    var buf: [128]u8 = undefined;
    var curl_failure: curl_pool.CurlFailure = .{ .code = 35 };
    const text = "TLS connect error: error:0A000126:SSL routines::unexpected eof while reading";
    @memcpy(curl_failure.text_buf[0..text.len], text);
    curl_failure.text_len = text.len;

    try std.testing.expectEqualStrings(
        "CurlPerformFailed: curl 35, " ++ text,
        try std.fmt.bufPrint(&buf, "{f}", .{FailureReason{ .err = error.CurlPerformFailed, .curl_failure = curl_failure }}),
    );

    curl_pool.last_curl_failure = curl_failure;
    try std.testing.expectEqualStrings("RemoteHttpFailed: curl 35, " ++ text, try std.fmt.bufPrint(&buf, "{f}", .{FailureReason.of(error.RemoteHttpFailed)}));
    try std.testing.expectEqualStrings("Timeout", try std.fmt.bufPrint(&buf, "{f}", .{FailureReason.of(error.Timeout)}));
    try std.testing.expectEqualStrings("RemoteRpcFailed", try std.fmt.bufPrint(&buf, "{f}", .{FailureReason.of(error.RemoteRpcFailed)}));

    curl_pool.last_curl_failure = .{};
    try std.testing.expectEqualStrings("RemoteHttpFailed", try std.fmt.bufPrint(&buf, "{f}", .{FailureReason.of(error.RemoteHttpFailed)}));
}

test "a failure warning for an oversized response names the limit and the server" {
    var buf: [128]u8 = undefined;
    grpc.Oversize.record(64 << 20, "https://cache.example.com");
    defer grpc.last_oversize = .{};
    try std.testing.expectEqualStrings(
        "ResponseTooLarge: a response from https://cache.example.com passed the 67108864-byte limit",
        try std.fmt.bufPrint(&buf, "{f}", .{FailureReason.of(error.ResponseTooLarge)}),
    );
    try std.testing.expectEqualStrings("Timeout", try std.fmt.bufPrint(&buf, "{f}", .{FailureReason.of(error.Timeout)}));
}
