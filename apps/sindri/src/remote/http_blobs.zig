const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const curl = @import("curl").c;
const curl_pool = @import("curl_pool.zig");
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

pub fn headResult(http_status: i64) BlobError!bool {
    if (commonError(http_status)) |err| return err;
    return switch (http_status) {
        200 => true,
        404 => false,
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
        contains: *const fn (ptr: *anyopaque, io: Io, digest: CasDigest) anyerror!bool,
    };

    pub fn put(self: BlobStore, io: Io, digest: CasDigest, src: Io.File) anyerror!void {
        return self.vtable.put(self.ptr, io, digest, src);
    }

    pub fn get(self: BlobStore, io: Io, digest: CasDigest, dest: *Download) anyerror!void {
        return self.vtable.get(self.ptr, io, digest, dest);
    }

    pub fn contains(self: BlobStore, io: Io, digest: CasDigest) anyerror!bool {
        return self.vtable.contains(self.ptr, io, digest);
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
        try grpc.ensureCurlGlobalInit();
        const trimmed = std.mem.trimEnd(u8, endpoint, "/");
        const https = std.mem.startsWith(u8, trimmed, "https://");
        if (!https and !std.mem.startsWith(u8, trimmed, "http://")) return error.InvalidUrl;

        const auth = try grpc.bearerLine(allocator, options.bearer_token);
        errdefer if (auth) |a| grpc.freeSecret(allocator, a);
        return .{
            .allocator = allocator,
            .endpoint = try allocator.dupe(u8, trimmed),
            .ca_bundle = if (https) grpc.systemCaBundle() else null,
            .authorization_line = auth,
            .connect_timeout_ms = options.connect_timeout_ms,
            .low_speed_bytes_per_s = options.low_speed_bytes_per_s,
            .low_speed_time_s = options.low_speed_time_s,
        };
    }

    pub fn deinit(self: *HttpBlobClient) void {
        self.allocator.free(self.endpoint);
        if (self.authorization_line) |a| grpc.freeSecret(self.allocator, a);
        self.* = undefined;
    }

    pub fn store(self: *HttpBlobClient) BlobStore {
        return .{ .ptr = self, .vtable = &.{ .put = putVtable, .get = getVtable, .contains = containsVtable } };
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

    fn containsVtable(ptr: *anyopaque, io: Io, digest: CasDigest) anyerror!bool {
        _ = io;
        const self: *HttpBlobClient = @ptrCast(@alignCast(ptr));
        return self.contains(digest);
    }

    pub fn put(self: *const HttpBlobClient, io: Io, digest: CasDigest, src: Io.File) BlobError!void {
        var ctx: ReadCtx = .{ .io = io, .file = src, .remaining = digest.size_bytes };
        var req = try self.begin(digest);
        defer req.deinit(self.allocator);
        req.header("content-type: application/octet-stream") catch return error.OutOfMemory;
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_UPLOAD, @as(c_long, 1));
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_INFILESIZE_LARGE, @as(curl.curl_off_t, @intCast(digest.size_bytes)));
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_READFUNCTION, &readCallback);
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_READDATA, &ctx);
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_SEEKFUNCTION, &seekCallback);
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_SEEKDATA, &ctx);
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_WRITEFUNCTION, &discardCallback);
        const status = try req.perform();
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
        const status = req.perform() catch |err| return ctx.err orelse err;
        if (ctx.err) |err| return err;
        return getResult(status);
    }

    pub fn contains(self: *const HttpBlobClient, digest: CasDigest) BlobError!bool {
        var req = try self.begin(digest);
        defer req.deinit(self.allocator);
        _ = curl.curl_easy_setopt(req.easy, curl.CURLOPT_NOBODY, @as(c_long, 1));
        return headResult(try req.perform());
    }

    fn begin(self: *const HttpBlobClient, digest: CasDigest) BlobError!Request {
        const url = try blobUrl(self.allocator, self.endpoint, digest);
        const easy = curl_pool.shared.acquire() orelse {
            self.allocator.free(url);
            return error.CurlInitFailed;
        };
        var req: Request = .{ .easy = easy, .url = url };
        errdefer req.deinit(self.allocator);

        req.header("user-agent: sindri-http/0.1") catch return error.OutOfMemory;
        req.header("expect:") catch return error.OutOfMemory;
        if (self.authorization_line) |line| req.header(line) catch return error.OutOfMemory;

        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_URL, url.ptr);
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_HTTP_VERSION, @as(c_long, @intCast(curl.CURL_HTTP_VERSION_2TLS)));
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_NOSIGNAL, @as(c_long, 1));
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_LOW_SPEED_LIMIT, @as(c_long, self.low_speed_bytes_per_s));
        _ = curl.curl_easy_setopt(easy, curl.CURLOPT_LOW_SPEED_TIME, @as(c_long, self.low_speed_time_s));
        if (self.connect_timeout_ms > 0) {
            _ = curl.curl_easy_setopt(easy, curl.CURLOPT_CONNECTTIMEOUT_MS, @as(c_long, self.connect_timeout_ms));
        }
        if (self.ca_bundle) |path| _ = curl.curl_easy_setopt(easy, curl.CURLOPT_CAINFO, path.ptr);
        return req;
    }
};

const Request = struct {
    easy: *curl.CURL,
    url: [:0]u8,
    headers: ?*curl.struct_curl_slist = null,

    fn header(self: *Request, line: [*:0]const u8) error{OutOfMemory}!void {
        self.headers = curl.curl_slist_append(self.headers, line) orelse return error.OutOfMemory;
    }

    fn perform(self: *Request) BlobError!i64 {
        _ = curl.curl_easy_setopt(self.easy, curl.CURLOPT_HTTPHEADER, self.headers);
        const rc = grpc.perform(self.easy);
        switch (rc) {
            curl.CURLE_OK => {},
            curl.CURLE_OPERATION_TIMEDOUT => return error.Timeout,
            curl.CURLE_ABORTED_BY_CALLBACK, curl.CURLE_READ_ERROR => return error.LocalReadFailed,
            curl.CURLE_WRITE_ERROR => return error.LocalWriteFailed,
            else => return error.RemoteHttpFailed,
        }
        var status: c_long = 0;
        _ = curl.curl_easy_getinfo(self.easy, curl.CURLINFO_RESPONSE_CODE, &status);
        return status;
    }

    fn deinit(self: *Request, allocator: Allocator) void {
        curl_pool.shared.release(self.easy);
        if (self.headers) |h| curl.curl_slist_free_all(h);
        allocator.free(self.url);
    }
};

const ReadCtx = struct {
    io: Io,
    file: Io.File,
    offset: u64 = 0,
    remaining: u64,
    failed: bool = false,
};

fn seekCallback(userdata: ?*anyopaque, offset: curl.curl_off_t, origin: c_int) callconv(.c) c_int {
    const ctx: *ReadCtx = @ptrCast(@alignCast(userdata orelse return curl.CURL_SEEKFUNC_FAIL));
    if (origin != curl.SEEK_SET or offset < 0) return curl.CURL_SEEKFUNC_CANTSEEK;
    const total = ctx.offset + ctx.remaining;
    const to: u64 = @intCast(offset);
    if (to > total) return curl.CURL_SEEKFUNC_FAIL;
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
    ctx.offset += n;
    ctx.remaining -= n;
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
    try std.testing.expectError(error.RemoteRateLimited, headResult(429));

    try getResult(200);
    try std.testing.expectError(error.RemoteBlobMissing, getResult(404));
    try std.testing.expectError(error.RemoteUnauthenticated, getResult(401));
    try std.testing.expectError(error.RemoteHttpFailed, getResult(502));

    try std.testing.expect(try headResult(200));
    try std.testing.expect(!try headResult(404));
    try std.testing.expectError(error.RemoteUnauthenticated, headResult(401));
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
