const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const curl = @import("curl").c;
const curl_pool = @import("../http/curl_pool.zig");
const digest_mod = @import("../cas/digest.zig");
const grpc = @import("grpc.zig");
const fetch = @import("../cas/fetch.zig");

pub const CasDigest = digest_mod.Digest;

pub const BlobError = error{
    RemoteBlobMissing,
    RemoteUnauthenticated,
    RemotePermissionDenied,
    RemoteBlobTooLarge,
    RemoteBlobRejected,
    RemoteHttpFailed,
    RemoteRateLimited,
    DownloadTooLong,
    LocalReadFailed,
    LocalWriteFailed,
    CorruptBlob,
    CurlInitFailed,
    Timeout,
} || Allocator.Error;

pub fn blobUrl(allocator: Allocator, endpoint: []const u8, digest: CasDigest) Allocator.Error![:0]u8 {
    const hex = digest.toHex();
    return std.fmt.allocPrintSentinel(allocator, "{s}/blobs/sha256/{s}", .{ std.mem.trimEnd(u8, endpoint, "/"), &hex }, 0);
}

fn commonError(http_status: i64) ?BlobError {
    return switch (http_status) {
        401 => error.RemoteUnauthenticated,
        403 => error.RemotePermissionDenied,
        429 => error.RemoteRateLimited,
        else => null,
    };
}

pub fn putResult(http_status: i64) BlobError!void {
    if (commonError(http_status)) |err| return err;
    return switch (http_status) {
        200, 201 => {},
        400, 411 => error.RemoteBlobRejected,
        413 => error.RemoteBlobTooLarge,
        else => error.RemoteHttpFailed,
    };
}

pub fn getResult(http_status: i64) BlobError!void {
    if (commonError(http_status)) |err| return err;
    return switch (http_status) {
        200 => {},
        404 => error.RemoteBlobMissing,
        else => error.RemoteHttpFailed,
    };
}

pub const Download = struct {
    io: Io,
    file: Io.File,
    expected: CasDigest,
    hasher: Sha256 = .init(.{}),
    written: u64 = 0,

    pub fn init(io: Io, file: Io.File, expected: CasDigest) Download {
        return .{ .io = io, .file = file, .expected = expected };
    }

    pub fn write(self: *Download, bytes: []const u8) BlobError!void {
        if (bytes.len > self.expected.size_bytes - self.written) return error.DownloadTooLong;
        self.hasher.update(bytes);
        self.file.writePositionalAll(self.io, bytes, self.written) catch return error.LocalWriteFailed;
        self.written += bytes.len;
    }

    pub fn verified(self: *Download) bool {
        if (self.written != self.expected.size_bytes) return false;
        var copy = self.hasher;
        var hash: [32]u8 = undefined;
        copy.final(&hash);
        return std.mem.eql(u8, &hash, &self.expected.hash);
    }
};

pub const BlobStore = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        put: *const fn (ptr: *anyopaque, io: Io, digest: CasDigest, src: Io.File) anyerror!void,
        get: *const fn (ptr: *anyopaque, io: Io, digest: CasDigest, dest: *Download) anyerror!void,
    };

    pub fn put(self: BlobStore, io: Io, digest: CasDigest, src: Io.File) anyerror!void {
        return self.vtable.put(self.ptr, io, digest, src);
    }

    pub fn get(self: BlobStore, io: Io, digest: CasDigest, dest: *Download) anyerror!void {
        return self.vtable.get(self.ptr, io, digest, dest);
    }
};

pub const ClientOptions = struct {
    bearer_token: ?[]const u8 = null,
    connect_timeout_ms: u32 = 0,
    low_speed_bytes_per_s: u32 = (fetch.Limits{}).low_speed_bytes_per_s,
    low_speed_time_s: u32 = (fetch.Limits{}).low_speed_time_s,
};

pub const HttpBlobClient = struct {
    allocator: Allocator,
    endpoint: []u8,
    ca_bundle: ?[:0]const u8 = null,
    authorization_line: ?[:0]u8 = null,
    connect_timeout_ms: u32,
    low_speed_bytes_per_s: u32,
    low_speed_time_s: u32,

    pub fn init(allocator: Allocator, endpoint: []const u8, options: ClientOptions) grpc.GrpcError!HttpBlobClient {
        try curl_pool.ensureCurlGlobalInit();
        const trimmed = std.mem.trimEnd(u8, endpoint, "/");
        const https = std.mem.startsWith(u8, trimmed, "https://");
        if (!https and !std.mem.startsWith(u8, trimmed, "http://")) return error.InvalidUrl;

        const auth = try curl_pool.bearerLine(allocator, trimmed, options.bearer_token);
        errdefer if (auth) |a| curl_pool.freeSecret(allocator, a);
        return .{
            .allocator = allocator,
            .endpoint = try allocator.dupe(u8, trimmed),
            .ca_bundle = if (https) curl_pool.systemCaBundle() else null,
            .authorization_line = auth,
            .connect_timeout_ms = options.connect_timeout_ms,
            .low_speed_bytes_per_s = options.low_speed_bytes_per_s,
            .low_speed_time_s = options.low_speed_time_s,
        };
    }

    pub fn deinit(self: *HttpBlobClient) void {
        self.allocator.free(self.endpoint);
        if (self.authorization_line) |a| curl_pool.freeSecret(self.allocator, a);
        self.* = undefined;
    }

    pub fn store(self: *HttpBlobClient) BlobStore {
        return .{ .ptr = self, .vtable = &.{ .put = putVtable, .get = getVtable } };
    }

    fn putVtable(ptr: *anyopaque, io: Io, digest: CasDigest, src: Io.File) anyerror!void {
        const self: *HttpBlobClient = @ptrCast(@alignCast(ptr));
        return self.put(io, digest, src);
    }

    fn getVtable(ptr: *anyopaque, io: Io, digest: CasDigest, dest: *Download) anyerror!void {
        _ = io;
        const self: *HttpBlobClient = @ptrCast(@alignCast(ptr));
        return self.get(digest, dest);
    }

    pub fn put(self: *const HttpBlobClient, io: Io, digest: CasDigest, src: Io.File) BlobError!void {
        var ctx: ReadCtx = .{ .io = io, .file = src, .remaining = digest.size_bytes, .expected_hash = digest.hash };
        if (digest.size_bytes == 0 and !ctx.verified()) return error.CorruptBlob;
        var req = try self.begin(digest);
        defer req.deinit(self.allocator);
        try req.header("content-type: application/octet-stream");
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_UPLOAD, @as(c_long, 1));
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_INFILESIZE_LARGE, @as(curl.curl_off_t, @intCast(digest.size_bytes)));
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_READFUNCTION, &readCallback);
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_READDATA, &ctx);
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_SEEKFUNCTION, &seekCallback);
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_SEEKDATA, &ctx);
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_WRITEFUNCTION, &discardCallback);
        const status = perform(&req) catch |err| return if (ctx.corrupt) error.CorruptBlob else err;
        if (ctx.corrupt) return error.CorruptBlob;
        if (ctx.failed) return error.LocalReadFailed;
        return putResult(status);
    }

    pub fn get(self: *const HttpBlobClient, digest: CasDigest, dest: *Download) BlobError!void {
        var req = try self.begin(digest);
        defer req.deinit(self.allocator);
        var ctx: WriteCtx = .{ .easy = req.easy, .dest = dest };
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_HTTPGET, @as(c_long, 1));
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_WRITEFUNCTION, &writeCallback);
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_WRITEDATA, &ctx);
        const status = perform(&req) catch |err| return ctx.err orelse err;
        if (ctx.err) |err| return err;
        return getResult(status);
    }

    fn begin(self: *const HttpBlobClient, digest: CasDigest) BlobError!Request {
        var req: Request = try .open(self.allocator, try blobUrl(self.allocator, self.endpoint, digest));
        errdefer req.deinit(self.allocator);

        try req.identify("user-agent: sindri-http/0.1");
        if (self.authorization_line) |line| try req.header(line);

        req.connect(self.ca_bundle, self.connect_timeout_ms);
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_HTTP_VERSION, @as(c_long, @intCast(curl.CURL_HTTP_VERSION_2TLS)));
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_LOW_SPEED_LIMIT, @as(c_long, self.low_speed_bytes_per_s));
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_LOW_SPEED_TIME, @as(c_long, self.low_speed_time_s));
        return req;
    }
};

const Request = curl_pool.Request;

fn perform(req: *Request) BlobError!i64 {
    const outcome = req.perform();
    return switch (outcome.rc) {
        curl.CURLE_OK => outcome.http_status,
        curl.CURLE_OPERATION_TIMEDOUT => error.Timeout,
        curl.CURLE_ABORTED_BY_CALLBACK, curl.CURLE_READ_ERROR => error.LocalReadFailed,
        curl.CURLE_WRITE_ERROR => error.LocalWriteFailed,
        else => error.RemoteHttpFailed,
    };
}

const ReadCtx = struct {
    io: Io,
    file: Io.File,
    offset: u64 = 0,
    remaining: u64,
    failed: bool = false,
    corrupt: bool = false,
    expected_hash: [32]u8,
    hasher: Sha256 = .init(.{}),
    hashed: ?u64 = 0,
    fn verified(self: *ReadCtx) bool {
        if (self.hashed == null) return false;
        var copy = self.hasher;
        var hash: [32]u8 = undefined;
        copy.final(&hash);
        return std.mem.eql(u8, &hash, &self.expected_hash);
    }
};

fn seekCallback(userdata: ?*anyopaque, offset: curl.curl_off_t, origin: c_int) callconv(.c) c_int {
    const ctx: *ReadCtx = @ptrCast(@alignCast(userdata orelse return curl.CURL_SEEKFUNC_FAIL));
    if (origin != curl.SEEK_SET or offset < 0) return curl.CURL_SEEKFUNC_CANTSEEK;
    const total = ctx.offset + ctx.remaining;
    const to: u64 = @intCast(offset);
    if (to > total) return curl.CURL_SEEKFUNC_FAIL;
    if (to == 0) {
        ctx.hasher = .init(.{});
        ctx.hashed = 0;
    } else {
        ctx.hashed = null;
    }
    ctx.offset = to;
    ctx.remaining = total - to;
    return curl.CURL_SEEKFUNC_OK;
}

fn readCallback(buffer: [*c]u8, size: usize, nitems: usize, userdata: ?*anyopaque) callconv(.c) usize {
    const ctx: *ReadCtx = @ptrCast(@alignCast(userdata orelse return curl.CURL_READFUNC_ABORT));
    const want: usize = @intCast(@min(@as(u64, size * nitems), ctx.remaining));
    if (want == 0) return 0;
    const n = ctx.file.readPositional(ctx.io, &.{buffer[0..want]}, ctx.offset) catch {
        ctx.failed = true;
        return curl.CURL_READFUNC_ABORT;
    };
    if (n == 0) {
        ctx.failed = true;
        return curl.CURL_READFUNC_ABORT;
    }
    if (ctx.hashed) |hashed| {
        if (hashed == ctx.offset) {
            ctx.hasher.update(buffer[0..n]);
            ctx.hashed = hashed + n;
        } else {
            ctx.hashed = null;
        }
    }
    ctx.offset += n;
    ctx.remaining -= n;
    if (ctx.remaining == 0 and !ctx.verified()) {
        ctx.corrupt = true;
        return curl.CURL_READFUNC_ABORT;
    }
    return n;
}

fn discardCallback(_: [*c]const u8, size: usize, nmemb: usize, _: ?*anyopaque) callconv(.c) usize {
    return size * nmemb;
}

const WriteCtx = struct {
    easy: *curl.CURL,
    dest: *Download,
    err: ?BlobError = null,
};

fn writeCallback(ptr: [*c]const u8, size: usize, nmemb: usize, userdata: ?*anyopaque) callconv(.c) usize {
    const ctx: *WriteCtx = @ptrCast(@alignCast(userdata orelse return 0));
    const total = size * nmemb;
    if (total == 0) return 0;
    var status: c_long = 0;
    _ = curl.curl_easy_getinfo(ctx.easy, curl.CURLINFO_RESPONSE_CODE, &status);
    if (status != 200) return total;
    ctx.dest.write(ptr[0..total]) catch |err| {
        ctx.err = err;
        return 0;
    };
    return total;
}

test "blobUrl joins the endpoint and the lowercase hex digest" {
    const gpa = std.testing.allocator;
    const d = CasDigest.fromBytes("hello");
    const url = try blobUrl(gpa, "https://cache.mimiskelda.dev/", d);
    defer gpa.free(url);
    try std.testing.expectEqualStrings(
        "https://cache.mimiskelda.dev/blobs/sha256/2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
        url,
    );
}

test "HTTP blob statuses map to the contract's outcomes" {
    try putResult(201);
    try putResult(200);
    try std.testing.expectError(error.RemoteBlobRejected, putResult(400));
    try std.testing.expectError(error.RemoteBlobRejected, putResult(411));
    try std.testing.expectError(error.RemoteBlobTooLarge, putResult(413));
    try std.testing.expectError(error.RemoteUnauthenticated, putResult(401));
    try std.testing.expectError(error.RemotePermissionDenied, putResult(403));
    try std.testing.expectError(error.RemoteHttpFailed, putResult(500));
    try std.testing.expectError(error.RemoteRateLimited, putResult(429));
    try std.testing.expectError(error.RemoteRateLimited, getResult(429));

    try getResult(200);
    try std.testing.expectError(error.RemoteBlobMissing, getResult(404));
    try std.testing.expectError(error.RemoteUnauthenticated, getResult(401));
    try std.testing.expectError(error.RemoteHttpFailed, getResult(502));
}

test "Download verifies the bytes it wrote and refuses more than the digest's size" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(io, "blob", .{ .read = true });
    defer file.close(io);

    const expected = CasDigest.fromBytes("hello world");
    var dl = Download.init(io, file, expected);
    try dl.write("hello ");
    try std.testing.expect(!dl.verified());
    try dl.write("world");
    try std.testing.expect(dl.verified());
    try std.testing.expectError(error.DownloadTooLong, dl.write("!"));

    var wrong = Download.init(io, file, expected);
    try wrong.write("hello_world");
    try std.testing.expect(!wrong.verified());
}

test "HttpBlobClient takes a bearer token only over https or to a loopback host" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.CleartextBearerToken, HttpBlobClient.init(gpa, "http://cache.example.com", .{ .bearer_token = "secret" }));
    for ([_][]const u8{ "https://cache.example.com", "http://127.0.0.1:1", "http://[::1]:1", "http://localhost:8787" }) |endpoint| {
        var client = try HttpBlobClient.init(gpa, endpoint, .{ .bearer_token = "secret" });
        client.deinit();
    }
    var anonymous = try HttpBlobClient.init(gpa, "http://cache.example.com", .{});
    anonymous.deinit();
}

test "readCallback verifies the hash across a rewind to the start and fails after any other seek" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const blob = "a blob the read callback streams in two parts";
    var file = try tmp.dir.createFile(io, "blob", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, blob, 0);
    const digest = CasDigest.fromBytes(blob);

    var buf: [blob.len]u8 = undefined;
    var rewound: ReadCtx = .{ .io = io, .file = file, .remaining = digest.size_bytes, .expected_hash = digest.hash };
    try std.testing.expectEqual(@as(usize, 10), readCallback(&buf, 1, 10, &rewound));
    try std.testing.expectEqual(@as(c_int, curl.CURL_SEEKFUNC_OK), seekCallback(&rewound, 0, curl.SEEK_SET));
    try std.testing.expectEqual(@as(usize, blob.len), readCallback(&buf, 1, buf.len, &rewound));
    try std.testing.expect(!rewound.corrupt);

    var skipped: ReadCtx = .{ .io = io, .file = file, .remaining = digest.size_bytes, .expected_hash = digest.hash };
    try std.testing.expectEqual(@as(usize, 10), readCallback(&buf, 1, 10, &skipped));
    try std.testing.expectEqual(@as(c_int, curl.CURL_SEEKFUNC_OK), seekCallback(&skipped, 5, curl.SEEK_SET));
    try std.testing.expectEqual(@as(usize, curl.CURL_READFUNC_ABORT), readCallback(&buf, 1, buf.len, &skipped));
    try std.testing.expect(skipped.corrupt);
}
